#if DEBUG
import AppKit
@_spi(ApplicationOwnership) import NetworkStorage
import Darwin
import ExplorerCore
@_spi(ApplicationOwnership) import LocalStorage
#if canImport(FileOperations)
@_spi(ApplicationOwnership) import FileOperations
#endif

/// Existing ordinary-app DEBUG verification. Every document is an authored in-memory value.
/// Only reservation/admission metadata and a bounded diagnostic JSON use a URL.
/// Reuses the editor's DEBUG-only task observations and local event boundary.
@MainActor enum EditorLineCommandVerification {
    private(set) static var isRunning = false
    private struct Failure: Error { let stage: String }
    private static func need(_ value: Bool, _ stage: String) throws { if !value { throw Failure(stage: stage) } }
    private static func same(_ a: String, _ b: String) -> Bool { a.utf16.elementsEqual(b.utf16) }
    private static func r(_ location: Int, _ length: Int = 0) -> NSRange { .init(location: location, length: length) }
    private static func value(_ text: String) throws -> TextDocumentValue {
        try .edited(text, format: .init(bom: false, lineEnding: .lf))
    }
    private static let yamlReferenceFixture = """
    ---
    native: &defaults { value: 1 }
    first: *defaults
    notes: |
      *defaults
    string: "*defaults"
    second: [*defaults]
    override: &defaults { value: 2 }
    third: *defaults
    ---
    native: &defaults { value: 3 }
    fresh: *defaults
    """

    private static func verifyJSON5SyntaxModel() throws {
        let text = #"""
        {
          // Generated JSON5.
          bare /* first property */: 'text { stays inside a string',
          'quoted': +0x2a,
          ratio: .5,
          trailing: 2.,
          special: -Infinity,
          group: {nested: [true,],},
        }
        """#
        try need(EditorOpeningSupport.syntax(forFilename: "Settings.JSON5") == .json5
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Settings.json5") == .json5,
            "JSON5 source opening and Preview")
        for filename in [".babelrc", ".babelrc.json", "Babel.config.json"] {
            try need(EditorOpeningSupport.syntax(forFilename: filename) == .json5
                && EditorOpeningSupport.inlineSourceLanguage(forFilename: filename) == .json5,
                "Babel configuration uses its documented static syntax")
        }
        for filename in ["TSConfig.json", "jsconfig.json"] {
            try need(EditorOpeningSupport.syntax(forFilename: filename) == .jsonc
                && EditorOpeningSupport.inlineSourceLanguage(forFilename: filename) == .jsonc,
                "JavaScript and TypeScript project configuration supports comments")
        }
        try need(EditorOpeningSupport.key(forFilename: ".babelrc") == "babelrc"
            && EditorOpeningSupport.recommendedTarget(for: "babelrc") == .traverse
            && EditorOpeningSupport.syntax(forFilename: "package.json") == .json
            && EditorOpeningSupport.syntax(forFilename: "babel.config.js") == .javascript,
            "Keep ordinary JSON and executable JavaScript configuration in their own modes")
        let syntax = TextSyntax.color(text, language: .json5)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "JSON5 syntax tokens") }
        let source = text as NSString
        let roles = tokens.map { (source.substring(with: $0.range), $0.kind) }
        try need(roles.filter { $0.1 == .number }.map(\.0) == ["+0x2a", ".5", "2."]
            && roles.filter { $0.1 == .literal }.map(\.0) == ["-Infinity", "true"], "JSON5 number and literal ranges")
        let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .json5,
            lines: EditorLineIndex(text), cancelled: { false })
        try need(outline.entries.map(\.title) == ["bare", "quoted", "ratio", "trailing", "special", "group", "nested"]
            && outline.entries.last?.depth == 1, "JSON5 property outline follows quote styles and nesting")
        guard case .checked(let clean, false) = try LocalJSONCheck.checkJSON5(text), clean.isEmpty,
              case .checked(let strict, false) = try LocalJSONCheck.check(text, allowsComments: true), !strict.isEmpty else {
            throw Failure(stage: "JSON5 syntax check keeps JSONC grammar independent")
        }
        let malformed = "{\n title: \"🧭\",\r\n fail: @,\n}"
        guard case .checked(let issues, false) = try LocalJSONCheck.checkJSON5(malformed), let issue = issues.first else {
            throw Failure(stage: "JSON5 refuses malformed syntax")
        }
        try need(issue.offset == (malformed as NSString).range(of: "@").location && issue.line == 3 && issue.column == 8,
            "JSON5 reports a checked UTF-16 location after non-ASCII and CRLF")
        let navigation = #"""
        { marker: '🧭', array: [+0x2a, {'a/b~': -Infinity,},],
          link: {$ref: '#/array/1/a~1b~0'}, }
        """#
        let locations = navigation as NSString
        let destination = locations.range(of: "-Infinity"), reference = locations.range(of: "'#/array/1/a~1b~0'")
        guard let pointer = LocalJSONPointer("/array/1/a~1b~0"),
              case .found(let references) = try LocalJSONPointer.references(to: destination, in: navigation,
                  allowsComments: false, allowsJSON5: true) else { throw Failure(stage: "JSON5 reference model") }
        try need(try pointer.location(in: navigation, allowsComments: false, allowsJSON5: true) == .found(destination.location)
            && LocalJSONPointer.containing(destination, in: navigation, allowsComments: false, allowsJSON5: true) == .found("/array/1/a~1b~0")
            && LocalJSONPointer.referencedValue(at: reference, in: navigation, allowsComments: false, allowsJSON5: true) == .found(destination.location)
            && references.ranges == [reference] && !references.hasMore,
            "JSON5 pointers and literal references preserve original UTF-16 locations")
        let duplicate = #"{name: 'first', 'name': 'second'}"#
        try need(try pointer.location(in: navigation, allowsComments: true) == .invalidDocument
            && pointer.location(in: duplicate, allowsComments: false, allowsJSON5: true) == .invalidDocument,
            "JSONC remains strict and ambiguous decoded JSON5 member names refuse")
        try need(EditorBracketPairing.plan("'", prefix: "{name: ", next: nil, ownsNextClose: false, language: .json5,
            enabled: true, jsonQuotes: true) == .insert("''", 39)
            && EditorBracketPairing.plan("'", prefix: "{name:'x", next: 39, ownsNextClose: true, language: .json5,
                enabled: true, jsonQuotes: true) == .skip
            && EditorBracketPairing.plan("{", prefix: "{name:'x", next: nil, ownsNextClose: false, language: .json5,
                enabled: true, jsonQuotes: true) == .native
            && EditorBracketPairing.plan("'", prefix: "{\"name\": ", next: nil, ownsNextClose: false, language: .jsonc,
                enabled: true, jsonQuotes: true) == .native, "JSON5 pairs quotes and protects quoted contents")
    }

    private static func verifyJSONRepeatedPropertyModel() throws {
        let text = #"""
        {
          "name": "Atlas 🧭",
          "nested": {
            /* 🧭 */ "name": "Ada",
            "\u006Eame": "Lin"
          }
        }
        """#
        let source = text as NSString
        let first = source.range(of: #""name": "Ada""#).location
        let repeated = source.range(of: #""\u006Eame""#).location
        guard case .checked(let issues, false) = try EditorJSONFormatting.checkEnclosingBlock(
            in: text, selection: r(repeated), allowsComments: true), let issue = issues.first else {
            throw Failure(stage: "Repeated key in checked JSONC block")
        }
        try need(issue.offset == repeated && issue.line == 5 && issue.column == 5
            && issue.firstProperty == .init(offset: first, line: 4, column: 14)
            && issue.jsonRepair == nil, "Both property offsets are relative to the full editor draft")
    }

    private static func verifyJSONPointerReferenceModel() async throws {
        let draft = ##"""
        {
          "data": {"🧭": 12},
          "uses": [{"$ref": "#/data/%F0%9F%A7%AD"}, {"$ref": "second.json#/data/%F0%9F%A7%AD"}],
          /* A literal pointer outside $ref carries no navigation. */
          "note": "#/data/%F0%9F%A7%AD",
        }
        """##
        let text = draft as NSString
        let first = text.range(of: ##""#/data/%F0%9F%A7%AD""##)
        guard case .found(let report) = try LocalJSONPointer.references(to: text.range(of: "12"), in: draft,
                                                                        allowsComments: true) else {
            throw Failure(stage: "Resolve the selected JSONC value")
        }
        try need(report.ranges == [first] && !report.hasMore && EditorLineIndex(draft).location(at: first.location)?.line == 3,
            "Exact local pointers select the current draft range")
        try need(try LocalJSONPointer.referencedValue(at: first, in: draft, allowsComments: true)
            == .found(text.range(of: "12").location), "Existing forward pointer navigation")
        let key = text.range(of: #""data""#)
        guard let target = try LocalJSONStructure.renameTarget(in: draft, at: key.location, allowsComments: true),
              target.referenceCount == 1, let edit = try target.edit(for: "new/data", in: draft, updatingReferences: true) else {
            throw Failure(stage: "Prepare rename and local reference rewrite")
        }
        let changed = text.replacingCharacters(in: edit.range, with: edit.text) as NSString
        let pointer = changed.range(of: ##""#/new~1data/%F0%9F%A7%AD""##)
        let resolved = try LocalJSONPointer.referencedValue(at: pointer, in: changed as String, allowsComments: true)
        try need(changed.substring(with: edit.selection) == #""new/data""# && pointer.location != NSNotFound
            && changed.range(of: "second.json#/data/").location != NSNotFound
            && resolved == .found(changed.range(of: "12").location), "Rewritten pointer and selected property")

        let record = ##"{"🧭":[432],"reference":{"$ref":"#/%F0%9F%A7%AD/0"}}"##
        let records = ##"{"🧭":[123],"$ref":"#/%F0%9F%A7%AD/0"}"## + "\r\n" + record
        let source = records as NSString
        let selection = source.range(of: "432")
        let fragment = source.range(of: ##""#/%F0%9F%A7%AD/0""##, options: .backwards)
        guard case .found(let matches) = try LocalJSONPointer.references(inJSONRecord: records, to: selection) else {
            throw Failure(stage: "Resolve references in the selected JSON Lines record")
        }
        try need(matches.ranges == [fragment] && !matches.hasMore
            && EditorLineIndex(records).location(at: fragment.location)?.line == 2,
            "JSON Lines reference results stay in the selected record")
        try need(try LocalJSONPointer.referencedValue(inJSONRecord: records, at: fragment) == .found(selection.location),
            "Follow a JSON Lines reference at its exact draft offset")

        try await Task.detached {
            let arrays = "[\"🧭\"]\r\n[2]\r\n"
            let mixed = "[1]\n{}\n"
            for sample in [records, arrays, mixed] {
                guard TextSyntaxLanguage.detected(in: sample) == .jsonLines,
                      case .checked(let issues, false) = try LocalJSONCheck.checkJSONLines(sample), issues.isEmpty else {
                    throw Failure(stage: "Complete LF and CRLF container records suggest JSON Lines")
                }
            }
            let invalid = ["\n{}\n{}", "{}\n\n{}", "{}\n \t\n{}", "{}\n{}\n\n", "{}\r{}", "{}\r \n{}",
                           "{}\u{2028}{}", "\u{feff}{}\n{}", "{\"key\":1,\"key\":2}\n{}"]
            for sample in invalid {
                guard TextSyntaxLanguage.detected(in: sample) != .jsonLines,
                      case .checked(let issues, false) = try LocalJSONCheck.checkJSONLines(sample), !issues.isEmpty else {
                    throw Failure(stage: "An invalid record must not supply a JSON Lines opening hint")
                }
            }
            let tooMany = String(repeating: "[]\n", count: 129)
            guard TextSyntaxLanguage.detected(in: "{}\n1") != .jsonLines,
                  TextSyntaxLanguage.detected(in: tooMany) != .jsonLines,
                  TextSyntaxLanguage.detected(in: "[\n[1],\n[2]\n]\n") == .json,
                  TextSyntaxLanguage.detected(in: arrays, cancelled: { true }) == nil else {
                throw Failure(stage: "JSON Lines hints require bounded container evidence and preserve regular JSON")
            }
            let value = try TextDocumentValue.original(Data(arrays.utf8))
            let request = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: UUID(), text: value.text,
                format: value.format, language: .plain, detectsLanguage: true)
            guard case .presentation(let prepared) = EditorPreparationOwner.prepare(request, .init()),
                  prepared.detectedLanguage == .jsonLines, prepared.syntaxLanguage.suggestedFilenameExtension == "jsonl",
                  prepared.value.encoded == value.encoded else {
                throw Failure(stage: "JSON Lines opening preparation suggests its suffix and preserves the exact draft")
            }
        }.value
    }

    private static func verifyYAMLLocalReferences() throws {
        let mapping = """
            openapi: 3.1.0
            components:
              schemas:
                "/Ocean~View":
                  name: Listed
            operation:
              $ref: "#/components/schemas/~1Ocean~0View/name"
            """
        func selected(_ value: String, in text: String) -> NSRange {
            let range = (text as NSString).range(of: value)
            return .init(location: range.location + 1, length: 0)
        }
        let pointer = "#/components/schemas/~1Ocean~0View/name"
        let name = (mapping as NSString).range(of: "name: Listed").location
        try UIVerification.require(try EditorYAMLBlockStructure.localReference(in: mapping, selected: selected(pointer, in: mapping)) == .found(name),
            "Follow a document-local reference to the written YAML mapping key")
        let sequence = """
            values:
              - first
              - "next"
            chosen:
              '$ref': '#/values/1'
            """
        let value = (sequence as NSString).range(of: "- \"next\"").location
        try UIVerification.require(try EditorYAMLBlockStructure.localReference(in: sequence,
            selected: selected("#/values/1", in: sequence)) == .found(value), "Use zero-based YAML sequence positions")
        let escaped = mapping.replacingOccurrences(of: "~0View", with: "%7E0View")
        try UIVerification.require(try EditorYAMLBlockStructure.localReference(in: escaped,
            selected: selected("#/components/", in: escaped)) == .found(name), "Interpret percent and tilde escapes")
        let duplicate = mapping + "\ncomponents:\n  something: else"
        try UIVerification.require(try EditorYAMLBlockStructure.localReference(in: duplicate,
            selected: selected(pointer, in: duplicate)) == .invalidDocument, "Do not choose through a repeated ancestor")
        let multiDocument = mapping + "\n---\nkey: other"
        try UIVerification.require(try EditorYAMLBlockStructure.localReference(in: multiDocument,
            selected: selected(pointer, in: multiDocument)) == .invalidDocument, "Refuse an ambiguous YAML document root")
        let external = mapping.replacingOccurrences(of: pointer, with: "other.yaml" + pointer)
        try UIVerification.require(try EditorYAMLBlockStructure.localReference(in: external,
            selected: selected("other.yaml", in: external)) == .missing, "Keep external references out of local navigation")
        let flow = "values: [first, second]\n$ref: '#/values/1'"
        try UIVerification.require(try EditorYAMLBlockStructure.localReference(in: flow,
            selected: selected("#/values/1", in: flow)) == .missing, "Do not invent a flow-sequence location")
    }

    private static func verifyFencedContentDetection() async throws {
        try await Task.detached {
            let ticks = String(repeating: "\u{60}", count: 3)
            let tildes = "~~~"
            let python = "def greet(name):\n    return name\n"
            let javascript = "const sample = require('./sample.js');\n"
            let named = "Here are two examples. 🧭\n\n" + ticks + "python\n" + python + ticks + "\n\n"
                + tildes + "javascript\n" + javascript + tildes + "\n"
            for breaks in ["\n", "\r\n", "\r"] {
                let sample = named.replacingOccurrences(of: "\n", with: breaks)
                guard TextSyntaxLanguage.detected(in: sample) == .markdown else {
                    throw Failure(stage: "Labelled Markdown examples do not supply the document's language")
                }
            }
            let wider = ticks + "\u{60}"
            let withShorterFence = wider + "python\n" + python + ticks + "\n" + javascript + wider + "\n"
            guard TextSyntaxLanguage.detected(in: withShorterFence) == .markdown,
                  TextSyntaxLanguage.detected(in: tildes + "\n" + python + tildes) == nil,
                  TextSyntaxLanguage.detected(in: ticks + "python\n" + python + tildes) == nil,
                  TextSyntaxLanguage.detected(in: "notes: |\n  ~~~python\n  def greet(name):\n    return name\n  ~~~\n") == nil,
                  TextSyntaxLanguage.detected(in: python + "\n\"\"\"\n" + ticks + "javascript\n" + javascript
                    + ticks + "\n\"\"\"\n") == .python else {
                throw Failure(stage: "Fence width, open examples, and declarations outside examples")
            }
            let prefix = ticks + "python\n" + python
            let padded = prefix + String(repeating: "a", count: 8_192 - prefix.count - ticks.count - 1)
                + "\n" + ticks + " has trailing text\n"
            guard TextSyntaxLanguage.detected(in: padded) == nil,
                  TextSyntaxLanguage.detected(in: named, cancelled: { true }) == nil else {
                throw Failure(stage: "A cut-off closing line or cancellation supplies no language hint")
            }
            let draft = try TextDocumentValue.original(Data(named.replacingOccurrences(of: "\n", with: "\r\n").utf8))
            for language in [TextSyntaxLanguage.plain, .swift] {
                let input = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: UUID(), text: draft.text,
                    format: draft.format, language: language, detectsLanguage: true)
                guard case .presentation(let prepared) = EditorPreparationOwner.prepare(input, .init()),
                      prepared.syntaxLanguage == (language == .plain ? .markdown : .swift),
                      prepared.detectedLanguage == (language == .plain ? .markdown : nil),
                      prepared.syntaxLanguage.suggestedFilenameExtension == (language == .plain ? "md" : "swift"),
                      prepared.value.encoded == draft.encoded else {
                    throw Failure(stage: "A Markdown filename hint preserves the original bytes and explicit language")
                }
            }
        }.value
    }

    private static func verifyYAMLBlockKeys() throws {
        let draft = """
        ---
        root: 🧭
        config:
          name: first
          name: second
          'quoted': first
          "quoted": second
          quoted: distinct
        values:
        - key: first
        - key: second
        notes: |
          name: content
          name: content
        root: again
        ---
        root: separate document
        """
        guard case .checked(let issues, false) = try EditorYAMLBlockStructure.checkKeys(draft) else {
            throw Failure(stage: "Check bounded YAML block keys")
        }
        try need(issues.map(\.line) == [5, 7, 15] && issues.map(\.firstProperty?.line) == [4, 6, 2],
            "Repeats are scoped to their mapping and document, with original locations")
        let source = draft as NSString
        try need(issues[0].offset == source.range(of: "name: second").location
            && issues[0].firstProperty?.offset == source.range(of: "name: first").location
            && issues[0].column == 3, "Repeated block keys report exact UTF-16 locations")
        let unsupported = ["outer: {name: first, name: second}", "? compound\n: one\n? compound\n: two",
            "!tag key: one\n!tag key: two", String(repeating: "# text\n", count: 20_000)]
        for input in unsupported {
            guard case .unavailable = try EditorYAMLBlockStructure.checkKeys(input) else {
                throw Failure(stage: "Report unchecked YAML coverage")
            }
        }
        guard case .checked(let many, true) = try EditorYAMLBlockStructure.checkKeys(String(repeating: "same: v\n", count: 80))
        else { throw Failure(stage: "Bound repeated YAML block key results") }
        try need(many.count == 64 && many.allSatisfy { $0.firstProperty?.line == 1 }, "At most 64 repeated keys")
    }

    private static func verifyYAMLReferenceModel() throws {
        let text = yamlReferenceFixture
        guard case .tokens(let tokens) = TextSyntax.color(text, language: .yaml),
              let anchor = tokens.firstIndex(where: { $0.kind == .yamlAnchor }),
              let overview = EditorYAMLSyntax.references(in: text as NSString, tokens: tokens, maximumAnchors: 8,
                cancelled: { false }) else { throw Failure(stage: "YAML reference summary") }
        try need(overview.anchors.map(\.aliases) == [2, 1, 1] && !overview.coverageIsPartial && overview.firstUnresolved == nil,
            "YAML reference counts respect definition and document")
        let query = EditorYAMLSyntax.AliasQuery(text: text, tokens: tokens, reference: anchor)
        try need(query.results(cancelled: { false })?.matches.map(\.line) == [3, 7], "YAML alias locations")
        let occupied = text + "\n---\noutside: &replacement {}\n"
        guard case .tokens(let renameTokens) = TextSyntax.color(occupied, language: .yaml),
              let selected = renameTokens.firstIndex(where: { $0.kind == .yamlAlias }),
              let rename = EditorYAMLSyntax.AliasQuery(text: occupied, tokens: renameTokens, reference: selected)
                .rename(cancelled: { false }), let edit = rename.replacement(for: "replacement"),
              let range = Range(edit.range, in: occupied) else { throw Failure(stage: "YAML rename preparation") }
        let renamed = occupied.replacingCharacters(in: range, with: edit.text)
        let expected = """
        ---
        native: &replacement { value: 1 }
        first: *replacement
        notes: |
          *defaults
        string: "*defaults"
        second: [*replacement]
        override: &defaults { value: 2 }
        third: *defaults
        ---
        native: &defaults { value: 3 }
        fresh: *defaults
        ---
        outside: &replacement {}

        """
        try need(rename.aliasCount == 2 && same(renamed, expected)
            && edit.selection == (renamed as NSString).range(of: "replacement", options: [],
                range: (renamed as NSString).range(of: "first: *replacement")),
            "YAML rename follows the selected definition and keeps surrounding text")
        let collision = "native: &defaults {}\ncopy: *defaults\nrelated: &other {}\n"
        let uncertain = "native: &defaults {}\ncopy: *defaults\ntagged: !custom &unclassified {}\n"
        guard case .tokens(let collisionTokens) = TextSyntax.color(collision, language: .yaml),
              case .tokens(let uncertainTokens) = TextSyntax.color(uncertain, language: .yaml),
              let collisionAnchor = collisionTokens.firstIndex(where: { $0.kind == .yamlAnchor }),
              let uncertainAnchor = uncertainTokens.firstIndex(where: { $0.kind == .yamlAnchor }),
              let checked = EditorYAMLSyntax.AliasQuery(text: collision, tokens: collisionTokens, reference: collisionAnchor)
                .rename(cancelled: { false }) else { throw Failure(stage: "YAML rename refusal probes") }
        try need(checked.validationMessage("other") != nil && checked.validationMessage("with space") != nil
            && EditorYAMLSyntax.AliasQuery(text: uncertain, tokens: uncertainTokens, reference: uncertainAnchor)
                .rename(cancelled: { false }) == nil, "YAML rename refuses collisions and unchecked references")
        let unresolved = "source: &defaults {}\n---\nmissing: *defaults\n"
        let partial = "&outside\nkey: *outside\n"
        guard case .tokens(let unresolvedTokens) = TextSyntax.color(unresolved, language: .yaml),
              case .tokens(let partialTokens) = TextSyntax.color(partial, language: .yaml) else {
            throw Failure(stage: "YAML reference coverage probes")
        }
        let issue = EditorYAMLSyntax.referenceIssue(in: unresolved as NSString, lines: .init(unresolved),
            tokens: unresolvedTokens, cancelled: { false })
        let unavailable = EditorYAMLSyntax.referenceIssue(in: partial as NSString, lines: .init(partial),
            tokens: partialTokens, cancelled: { false })
        try need(issue.diagnostic?.line == 3 && !issue.partial && unavailable.diagnostic == nil && unavailable.partial,
            "YAML unresolved-reference check withholds uncertain diagnostics")
    }

    private static func lookupCallParameters(_ marked: String, language: TextSyntaxLanguage, includesArgumentTemplates: Bool = false,
                                             cancelled: @escaping @Sendable () -> Bool = { false }) throws -> EditorCallParameterQuery.Result? {
        let marker = (marked as NSString).range(of: "¦")
        guard let range = Range(marker, in: marked) else { throw Failure(stage: "Parameter caret marker") }
        let text = marked.replacingCharacters(in: range, with: "")
        let syntax = TextSyntax.color(text, language: language)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "Parameter syntax") }
        let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: language,
            lines: .init(text), preparedDelimiters: EditorDelimiterWalk.capture(in: text, syntax: syntax, language: language, cancelled: { false }),
            cancelled: { false })
        return EditorCallParameterQuery(text: text, tokens: tokens, outline: outline, language: language, caret: marker.location)
            .matches(includeArgumentTemplates: includesArgumentTemplates, cancelled: cancelled)
    }

    private static func verifyPythonDocstringModel() throws {
        func insert(_ draft: String) throws -> (String, EditorIndentationReplacement?) {
            let marker = (draft as NSString).range(of: "¦")
            guard let range = Range(marker, in: draft) else { throw Failure(stage: "Python header caret") }
            let text = draft.replacingCharacters(in: range, with: "")
            let syntax = TextSyntax.color(text, language: .python)
            let lines = EditorLineIndex(text)
            let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .python, lines: lines,
                preparedDelimiters: EditorDelimiterWalk.capture(in: text, syntax: syntax, language: .python, cancelled: { false }),
                cancelled: { false })
            let selection = NSRange(location: marker.location, length: 0)
            guard let scope = outline.scopes.last(where: { $0.pythonDocstring(at: marker.location, in: text as NSString, lines: lines) != nil }),
                  case .replace(let edit) = EditorLineCommands.plan(.insertPythonDocstring(scope), text: text,
                      selection: selection, maximumBytes: 8_192) else { return (text, nil) }
            return ((text as NSString).replacingCharacters(in: edit.range, with: edit.text), edit)
        }
        let (body, inserted) = try insert("class Service:\n\tasync def load(\n\t\tself, name: str¦\n\t):\n\t\t# Keep this note\n\t\treturn name\n")
        try UIVerification.require(body == "class Service:\n\tasync def load(\n\t\tself, name: str\n\t):\n\t\t# Keep this note\n\t\t\"\"\"Summary.\"\"\"\n\t\treturn name\n",
            "Place documentation before the first body statement using exact indentation")
        guard let inserted else { throw Failure(stage: "Python docstring insertion") }
        try UIVerification.require((body as NSString).substring(with: inserted.selection) == "Summary.",
            "Select just the summary for replacement")
        let classResult = try insert("class R¦eport:\n    pass")
        try UIVerification.require(classResult.0 == "class Report:\n    \"\"\"Summary.\"\"\"\n    pass", "Insert in a class suite")
        let refused = [
            "def ready(¦):\n    \"Already documented.\"\n    pass",
            "def ready(¦):\n    R'''Already documented.'''\n    pass",
            "def ready(¦):\n    (\"Already\" \" documented.\")\n    pass",
            "def ready(¦):\n    \\\n      \"Already documented.\"\n    pass",
            "def ready(¦): return True",
            "def ready(¦):\n    # An incomplete draft",
            "def ready():\n    ¦return True",
            "\"\"\"def ready(¦):\n    pass\n\"\"\"",
        ]
        for draft in refused {
            let result = try insert(draft)
            try UIVerification.require(result.1 == nil, "Do not add a docstring to this Python location")
        }
    }

    private static func verifySwiftArgumentTemplateModel() throws {
        let declaration = "func deliver(_ title: String, retry limit: Int = 1, to destination: inout String, values entries: String...) {}"
        let draft = declaration + "\nlet result = deliver( ¦ )"
        guard let result = try lookupCallParameters(draft, language: .swift, includesArgumentTemplates: true),
              let range = result.emptyArguments, let template = result.candidates.first?.argumentTemplate else {
            throw Failure(stage: "Recognize the empty direct Swift call")
        }
        try need(template.text == "<#title#>, to: &<#destination#>, values: <#entries#>"
            && range.length == 2 && result.candidates.count == 1, "Required arguments, labels, inout and variadic placement")
        var fields = template.positions(startingAt: range.location)
        let replaced = fields.current
        let emoji = "🧭"
        let newRange = r(replaced.location, emoji.utf16.count)
        let delta = newRange.length - replaced.length
        let expectedEnd = range.location + template.text.utf16.count + 1 + delta
        try need(fields.followEdit(newRange, delta: delta, length: expectedEnd) && fields.current == newRange,
            "The first field follows the actual UTF-16 replacement")
        let second = fields.step(forward: true).selection
        let originalSecond = (template.text as NSString).range(of: "<#destination#>")
        try need(second == r(range.location + originalSecond.location + delta, originalSecond.length),
            "The remaining field moves by the exact UTF-16 delta")
        try need(fields.step(forward: false).selection == newRange && !fields.followEdit(r(0), delta: 0, length: expectedEnd),
            "Shift-Tab returns to the edited field and an unrelated edit retires the session")
        _ = fields.step(forward: true)
        _ = fields.step(forward: true)
        let exit = fields.step(forward: true)
        try need(exit.finished && exit.selection == r(expectedEnd), "Tab exits after the closing parenthesis")
        for call in ["deliver(¦existing)", "other.deliver(¦)", #"let text = "deliver(¦)""#, "func deliver(¦) {}"] {
            let excluded = try lookupCallParameters(declaration + "\n" + call, language: .swift, includesArgumentTemplates: true)
            try need(excluded?.candidates.isEmpty != false, "Existing arguments, member calls, strings and declarations do not offer insertion")
        }
        let optional = try lookupCallParameters("func options(retry: Int = 4) {}\noptions(¦)", language: .swift,
            includesArgumentTemplates: true)
        try need(optional?.candidates.isEmpty == true, "No placeholder is needed when every argument defaults")

        let scoped = """
            func render(global: Int) {}
            struct Canvas {
                func render(width: Int, height: Int) {}
                static
                func render(snapshot: String) {}
                func update() {
                    self.render(INSTANCE)
                }
                static func refresh() {
                    self.render(TYPE)
                }
            }
            """
        let instance = try lookupCallParameters(scoped.replacingOccurrences(of: "INSTANCE", with: "¦"),
            language: .swift, includesArgumentTemplates: true)
        try need(instance?.candidates.count == 1 && instance?.candidates.first?.argumentTemplate?.text
            == "width: <#width#>, height: <#height#>", "Swift self uses the enclosing type's instance signature")
        let type = try lookupCallParameters(scoped.replacingOccurrences(of: "TYPE", with: "¦"),
            language: .swift, includesArgumentTemplates: true)
        try need(type?.candidates.count == 1 && type?.candidates.first?.argumentTemplate?.text
            == "snapshot: <#snapshot#>", "Swift type methods have a separate self context")
    }

    private static func verifyPythonTypeAliasModel() throws {
        let text = """
            type Identifier = str | int
            type ArrayOf[
                # Checked type parameters can span several lines.
                T: tuple[str, int],
            ] = list[T]
            class Ledger:
                type Entry = tuple[str, int]
                def items(self) -> list[Entry]:
                    return []
            type Στοιχείο = str
            type = "an ordinary Python name"
            type[0] = int
            type Comparison == str
            type Duplicate[T, T] = list[T]
            type Missing = # unfinished
            type return = str
            # type Comment = str
            quoted = '''
            type String = str
            '''
            values = [
                type Continued = str
            ]
            """
        let syntax = TextSyntax.color(text, language: .python), lines = EditorLineIndex(text)
        let delimiters = EditorDelimiterWalk.capture(in: text, syntax: syntax, language: .python, cancelled: { false })
        let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .python, lines: lines,
            preparedDelimiters: delimiters, cancelled: { false })
        let aliases = outline.entries.filter { $0.kind == .typeAlias }
        try need(outline.availability == .ready && aliases.map(\.title) == ["Identifier", "ArrayOf", "Entry", "Στοιχείο"],
            "Recognize aliases but exclude bare type expressions, malformed declarations, comments and strings")
        guard let generic = aliases.first(where: { $0.title == "ArrayOf" }), let parameters = generic.pythonTypeParameters,
              let member = aliases.first(where: { $0.title == "Entry" }) else { throw Failure(stage: "Python alias declaration") }
        let declaration = (text as NSString).range(of: "type ArrayOf").location
        let sourceParameters = (text as NSString).substring(with: NSRange(location: parameters.lowerBound, length: parameters.count))
        try need(generic.offset == declaration && generic.line == 2 && sourceParameters.hasSuffix("T: tuple[str, int],\n]"),
            "Use the exact source offset and balanced multiline parameter clause")
        try need(member.depth == 1 && outline.scope(containing: r(member.offset))?.entry.title == "Ledger"
            && !outline.scopes.contains { $0.entry.kind == .typeAlias }, "An alias belongs to its class without introducing a body")
        try need(outline.completions(for: "Arr", language: .python, near: text.utf16.count, allowsAbbreviations: false).first == generic,
            "Offer the alias declaration for local name completion")
        let call = try lookupCallParameters("type Identifier = str\nIdentifier(¦)", language: .python, includesArgumentTemplates: true)
        try need(call?.candidates.isEmpty != false, "A type alias has no runtime argument template")
    }

    private static func verifyPythonArgumentTemplateModel() throws {
        let declaration = #"def deliver(title: str, /, path: str, retries=2, *items, flush: bool, meta: dict = {"copy": 0}, **options):"#
            + "\n    return title\n"
        func template(_ source: String) throws -> EditorArgumentTemplate? {
            try lookupCallParameters(source, language: .python, includesArgumentTemplates: true)?.candidates.first?.argumentTemplate
        }
        let result = try template(declaration + "deliver( ¦ )")
        try need(result?.language == .python && result?.text == "<#title#>, path=<#path#>, flush=<#flush#>",
            "Required positional and keyword arguments use their Python calling convention")
        try need(try template("def keep(*, label, count=1):\n    pass\nkeep(¦)")?.text == "label=<#label#>",
            "The bare keyword-only separator does not add a field")
        let generic = "def transform[T: tuple[str, int], U](value: T, /, *, result: U, retries=1):\n    return value\n"
        try need(try template(generic + "transform(¦)")?.text == "<#value#>, result=<#result#>",
            "Python generic type parameters stay out of runtime argument insertion")
        let genericHelp = try lookupCallParameters(generic + "transform(payload, result=¦)", language: .python)
        try need(genericHelp?.candidates.first?.parameter == "result: U"
            && genericHelp?.candidates.first?.signature.hasPrefix("transform[T: tuple[str, int], U](value: T") == true,
            "Python call help uses the generic declaration and highlights a runtime parameter")
        let continued = "def convert[\n    # Input type\n    T,\n](value: T):\n    return value\nconvert(¦)"
        try need(try template(continued)?.text == "value=<#value#>", "A checked multiline type parameter list keeps its signature")
        for unsupportedGeneric in [
            generic + "transform = replacement\ntransform(¦)",
            generic + "transform[int](¦)",
            generic.replacingOccurrences(of: "[T: tuple[str, int], U]", with: "[T, T]") + "transform(¦)",
            generic.replacingOccurrences(of: "[T: tuple[str, int], U]", with: "[T:]") + "transform(¦)",
        ] {
            try need(try template(unsupportedGeneric) == nil, "Withhold a template for an ambiguous or invalid generic call")
        }
        let method = """
        class Canvas:
            def draw(self):
                self . render(¦)
            def render(self, layer, /, retries=2, *, color):
                pass
        """
        try need(try template(method)?.text == "<#layer#>, color=<#color#>",
            "A same-class bound call skips self even when the declaration follows the call")
        let genericMethod = method.replacingOccurrences(of: "def render(self, layer", with: "def render[T](self, layer: T")
        try need(try template(genericMethod)?.text == "<#layer#>, color=<#color#>",
            "A checked generic instance method skips its receiver")
        let keyword = method.replacingOccurrences(of: "(¦)", with: "(layer, color=¦)")
        let help = try lookupCallParameters(keyword, language: .python)
        try need(help?.candidates.first?.parameter == "color", "The bound call highlights the requested keyword parameter")
        let classMethod = """
        class Canvas:
            @classmethod
            def new(cls):
                cls.build(¦)
            @classmethod
            def build(cls, title, *, width):
                pass
        """
        try need(try template(classMethod)?.text == "title=<#title#>, width=<#width#>", "A class method skips cls")
        let constructor = "class Report:\n    \"\"\"A small report.\"\"\"\n"
            + "    def __init__(self, title, /, path, *, fresh, retries=2):\n        pass\n"
        let construct = "\nreport = Report(¦)"
        try need(try template(constructor + construct)?.text == "<#title#>, path=<#path#>, fresh=<#fresh#>",
            "A direct constructor uses the checked initializer, skips self, and follows the required arguments")
        let constructionHelp = try lookupCallParameters(constructor + "\nReport('name', path=¦)", language: .python)
        try need(constructionHelp?.candidates.first?.signature == "Report(title, /, path, *, fresh, retries=2)"
            && constructionHelp?.candidates.first?.parameter == "path", "Call help shows a constructor signature without its receiver")
        let genericClass = "class Envelope[T: tuple[str, int]]:\n    def __init__(self, payload: T, *, label: str):\n        pass\n"
        let genericConstructor = try lookupCallParameters(genericClass + "pack = Envelope(¦)", language: .python,
            includesArgumentTemplates: true)
        try need(genericConstructor?.candidates.first?.signature == "Envelope[T: tuple[str, int]](payload: T, *, label: str)"
            && genericConstructor?.candidates.first?.argumentTemplate?.text == "payload=<#payload#>, label=<#label#>",
            "The checked generic constructor shows class type parameters and inserts only runtime arguments")
        let rebound = genericClass + "type Envelope = int\npack = Envelope(¦)"
        try need(try template(rebound) == nil, "A same-name alias withholds the original generic constructor template")
        try need(try template(constructor + "\nReport('old', '/tmp', fresh=True)" + construct) != nil,
            "A previously completed call does not rebind the constructor")
        let factory = "class Report:\n    @classmethod\n    # Describe the factory.\n    def open(cls, title, /, path, *, fresh=True):\n        pass\n"
        let factoryCall = "\nreport = Report.open(¦)"
        try need(try template(factory + factoryCall)?.text == "<#title#>, path=<#path#>",
            "A local class method uses its positional-only and required named values")
        let factoryHelp = try lookupCallParameters(factory + "\nReport . open('name', path=¦)", language: .python)
        try need(factoryHelp?.candidates.first?.signature == "open(title, /, path, *, fresh=True)"
            && factoryHelp?.candidates.first?.parameter == "path", "Class method help skips the bound class argument")
        let utility = factory.replacingOccurrences(of: "@classmethod", with: "@staticmethod")
        try need(try template(utility + factoryCall)?.text == "<#cls#>, <#title#>, path=<#path#>",
            "A static method retains every required argument, regardless of its name")
        let utilityHelp = try lookupCallParameters(utility + "\nReport.open(¦)", language: .python)
        try need(utilityHelp?.candidates.first?.signature == "open(cls, title, /, path, *, fresh=True)"
            && utilityHelp?.candidates.first?.parameter == "cls", "Static method help shows the first declared argument")
        let instance = "class Report:\n    def render(self, title, /, *, theme, copies=1):\n        pass\n"
        let assignment = "\nreport = Report()\n"
        let instanceCall = "result = report . render(¦)"
        try need(try template(instance + assignment + instanceCall)?.text == "<#title#>, theme=<#theme#>",
            "Plain module-level construction enables the bound instance method and omits self")
        let instanceHelp = try lookupCallParameters(instance + "\nreport = Report() # Checked inline comment\n\nreport.render('title', theme=¦)", language: .python)
        try need(instanceHelp?.candidates.first?.signature == "render(title, /, *, theme, copies=1)"
            && instanceHelp?.candidates.first?.parameter == "theme", "Assigned instance method help shows its actual argument")
        let overridden = instance + "    def __init__(self):\n        self.render = replacement\n"
        let unsupported = [
            declaration + "other.deliver(¦)",
            declaration + "deliver(¦existing)",
            declaration + #"label = "deliver(¦)""#,
            declaration + "def deliver(other):\n    pass\ndeliver(¦)",
            "class Base:\n    def deliver(self, name):\n        pass\ndeliver(¦)",
            "def no_parameters(*args, **kwargs):\n    pass\nno_parameters(¦)",
            "def transform(job=lambda x, y: x, *, flag):\n    pass\ntransform(¦)",
            "deliver(¦)\n" + declaration,
            method.replacingOccurrences(of: "self . render", with: "other.self.render"),
            method.replacingOccurrences(of: "    def render", with: "    @staticmethod\n    def render"),
            method + "\n    def render(self, layer):\n        pass",
            classMethod.replacingOccurrences(of: "    @classmethod\n    def build(cls", with: "    def build(self"),
            constructor.replacingOccurrences(of: "class Report:", with: "class Report(Base):") + construct,
            "@decorator(\n    other,\n)\n# A comment between the decorator and class\n" + constructor + construct,
            constructor.replacingOccurrences(of: "    def __init__", with: "    @decorate(\n        flag=True,\n    )\n    # Attached decorator\n    def __init__") + construct,
            constructor.replacingOccurrences(of: "    def __init__", with: "    async def __init__") + construct,
            constructor + "    __init__ = other\n" + construct,
            constructor + "    __new__ = other\n" + construct,
            constructor + "\nReport = replacement" + construct,
            constructor + "\nReport.__init__ = replacement" + construct,
            constructor + "\ndef later():\n    return Report(¦)",
            "class Report:\n    if enabled:\n        def __init__(self, label):\n            pass\n" + construct,
            factory.replacingOccurrences(of: "    @classmethod", with: "    @decorate\n\n    @classmethod") + factoryCall,
            factory + "    open = replacement\n" + factoryCall,
            "classmethod = other\n" + factory + factoryCall,
            "staticmethod = other\n" + utility + factoryCall,
            utility.replacingOccurrences(of: "    @staticmethod", with: "    @staticmethod\n    @decorate") + factoryCall,
            utility + "\nReport.open = replacement\n" + factoryCall,
            factory + "\nReport.open = replacement\n" + factoryCall,
            factory + "\npackage.Report.open(¦)",
            factory + "\ndef later():\n    return Report.open(¦)",
            instance + assignment + "report = other\n" + instanceCall,
            instance + assignment + "report.render = other\n" + instanceCall,
            instance + assignment + "Report.render = other\n" + instanceCall,
            instance + "\nreport = Report().current\n" + instanceCall,
            instance + "\nreport = factory.Report()\n" + instanceCall,
            instance + "\nif good:\n    report = Report()\n" + instanceCall,
            instance + "\ntext = \"\"\"\nreport = Report()\n\"\"\"\n" + instanceCall,
            overridden + assignment + instanceCall,
            instance + "    def __getattribute__(self, key):\n        pass\n" + assignment + instanceCall,
        ]
        for example in unsupported {
            try need(try template(example) == nil, "Ambiguous, member, absent and nonempty Python calls do not create fields")
        }
        let snippets = EditorCodeSnippet.available(for: .python).map(\.title)
        try need(snippets.contains("Class") && snippets.contains("Async Function"), "Python offers class and async-function snippets")
    }

    private static func verifyPythonReceiverDeclarationModel() throws {
        let draft = """
        def render(standalone):
            return standalone

        class Other:
            def render(self, unrelated):
                return unrelated

        class Canvas:
            def render(self, target):
                return target

            def draw(self):
                self . render()
                other.render()
                def local(self):
                    self.render()

            @classmethod
            def draw_shared(cls):
                cls.render()

            @staticmethod
            def draw_static(self):
                self.render(None)

        class Derived(Canvas):
            def render(self, different):
                return different

            def trace(self):
                super ( ) . render("trace")
                super().ren

            @classmethod
            def trace_shared(cls):
                super().render("shared")

        class Ambiguous(Canvas, Other):
            def trace(self):
                super().render("ambiguous")

        class External(pkg.Canvas):
            def trace(self):
                super().render("external")
        """
        let source = draft as NSString, lines = EditorLineIndex(draft)
        let syntax = TextSyntax.color(draft, language: .python)
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .python, lines: lines,
            preparedDelimiters: EditorDelimiterWalk.capture(in: draft, syntax: syntax, cancelled: { false }), cancelled: { false })
        func declarations(for call: String, name token: String = "render", matchingPrefix: Bool = false) -> [EditorDocumentOutline.Entry]? {
            let offset = source.range(of: call, options: .literal).location
            guard offset != NSNotFound, let name = call.range(of: token) else { return nil }
            return outline.pythonReceiverMembers(for: NSRange(location: offset + name.lowerBound.utf16Offset(in: call), length: token.utf16.count),
                in: source, lines: lines, matchingPrefix: matchingPrefix)?.declarations
        }
        let own = source.range(of: "def render(self, target)").location
        try need(declarations(for: "self . render()")?.map(\.offset) == [own], "follow-self-to-the-current-python-class")
        try need(declarations(for: "cls.render()")?.map(\.offset) == [own], "follow-cls-from-an-explicit-classmethod")
        try need(declarations(for: "other.render()") == nil, "leave-ordinary-draft-name-lookup-available")
        try need(declarations(for: "self.render()")?.isEmpty == true, "reject-self-inside-a-nested-function")
        try need(declarations(for: "self.render(None)")?.isEmpty == true, "ignore-static-method-with-unbound-self")
        try need(declarations(for: "super ( ) . render(\"trace\")")?.map(\.offset) == [own], "follow-super-to-the-single-local-base")
        try need(declarations(for: "super().render(\"shared\")")?.map(\.offset) == [own], "follow-super-from-a-classmethod")
        try need(declarations(for: "super().render(\"ambiguous\")")?.isEmpty == true, "no-multiple-inheritance-guess")
        try need(declarations(for: "super().render(\"external\")")?.isEmpty == true, "no-qualified-base-guess")
        try need(declarations(for: "super().ren\n", name: "ren", matchingPrefix: true)?.map(\.offset) == [own],
            "complete-a-partial-super-method-from-its-base")
        try need(EditorOpeningSupport.extensions.contains("pyi") && EditorOpeningSupport.syntax(forFilename: "Generated.pyi") == .python,
            "python-type-stubs-use-the-python-editor-route")

        let call = try lookupCallParameters("""
        class Origin:
            def visit(self, target, mode):
                pass

        class Target(Origin):
            def visit(self, replacement):
                super().visit(¦)
        """, language: .python, includesArgumentTemplates: true)
        try need(call?.candidates.first?.argumentTemplate?.text == "target=<#target#>, mode=<#mode#>",
            "insert-base-method-fields-without-self")
    }

    private static func verifyCallParameterModel() throws {
        func lookup(_ marked: String, language: TextSyntaxLanguage = .swift,
                    cancelled: @escaping @Sendable () -> Bool = { false }) throws -> EditorCallParameterQuery.Result? {
            try lookupCallParameters(marked, language: language, cancelled: cancelled)
        }
        let declarations = """
        func deliver(_ content: String, retry count: Int = 1, to path: String) {}
        func deliver(_ content: Int, to address: String) {}
        func nested(_ content: String, with options: [String]) -> String { content }
        struct Elsewhere {
            func deliver(_ contents: String, to foreign: String) {}
        }

        """
        let open = try lookup(declarations + #"let pending = deliver("body, with comma", to: ¦"#)
        try need(open?.name == "deliver" && open?.argument == 2 && open?.candidates.count == 2
            && Set(open?.candidates.compactMap(\.parameter) ?? []) == ["to path: String", "to address: String"],
            "open call reuses the explicit label after a default parameter")
        let nested = try lookup(declarations + #"let pending = deliver(nested("one,two", with: ["a", "¦b"]), to: "path")"#)
        try need(nested?.name == "nested" && nested?.argument == 2 && nested?.candidates.first?.parameter == "with options: [String]",
            "innermost call ignores separators in literals and brackets")
        let aligned = try lookup("func combine(label first: String, _ second: String) {}\ncombine(label: \"one\", ¦)")
        try need(aligned?.candidates.first?.parameter == "_ second: String", "A prior matching label preserves position")
        let generic = try lookup("func keep(_ items: Dictionary<String, Int>, copy: Bool) {}\nlet local = keep(payload, ¦)")
        try need(generic?.candidates.first?.signature.contains("Dictionary<String, Int>") == true
            && generic?.candidates.first?.parameter == nil, "uncertain generic separators show the exact signature only")
        let member = try lookup(declarations + "Elsewhere().deliver(¦)")
        let cancelled = try lookup(declarations + "deliver(¦)", cancelled: { true })
        try need(member == nil && cancelled == nil, "member calls and cancelled input do not offer unrelated results")

        let initializer = """
        struct Delivery {
            init(_ file: String, to destination: String, attempts: Int = 3) {}
        }

        """
        let creation = try lookup(initializer + "let delivery = Delivery(\"thing\", to: ¦)")
        try need(creation?.name == "Delivery" && creation?.candidates.first?.parameter == "to destination: String"
            && creation?.candidates.first?.entry.title == "init", "Show the matching Swift initializer and its argument label")
        let template = try lookupCallParameters(initializer + "let first = Delivery(\"one\", to: \"test\")\nlet next = Delivery(¦)",
            language: .swift, includesArgumentTemplates: true)
        try need(template?.candidates.first?.argumentTemplate?.text == "<#file#>, to: <#destination#>",
            "Fill Swift initializer arguments while skipping declared defaults")
        let alternative = initializer.replacingOccurrences(of: "    init(_ file", with: "    init(name: String) {}\n    init(_ file")
        let genericInitializer = initializer.replacingOccurrences(of: "struct Delivery", with: "struct Delivery<Value>")
        let hiddenInitializer = initializer.replacingOccurrences(of: "    init(", with: "    private init(")
        for draft in [alternative, genericInitializer, hiddenInitializer, initializer + "\nlet Delivery = other\n"] {
            try need(try lookup(draft + "\nDelivery(¦)") == nil, "Withhold ambiguous or unavailable Swift initializers")
        }

        let python = """
        def read(path, /, mode="r", *, encoding: str = "utf-8"):
            return path

        class Other:
            def read(self, path, encoding="raw"):
                pass

        """
        func pythonParameter(_ call: String) throws -> String? {
            let result = try lookup(python + call, language: .python)
            try need(result?.candidates.count == 1, "Python direct call excludes the class member")
            return result?.candidates.first?.parameter
        }
        let keyword = try pythonParameter("read(\"notes\", encoding=¦)")
        let position = try pythonParameter("read(\"notes\", ¦)")
        let positionalOnly = try pythonParameter("read(path=¦)")
        let keywordOnly = try pythonParameter("read(\"notes\", \"w\", ¦)")
        let unpacked = try pythonParameter("read(*args, ¦)")
        let equality = try pythonParameter("read(mode==¦)")
        try need(keyword == #"encoding: str = "utf-8""# && position == #"mode="r""# && positionalOnly == nil
            && keywordOnly == nil && unpacked == nil && equality == "path", "Python respects positional and keyword-only parameters")

        let kotlin = """
        fun render(scale: Int = 1, text: String) = text
        fun String.render(text: String) = this + text
        fun collect(vararg chunks: String, label: String = "Text") = chunks.size

        """
        let named = try lookup(kotlin + "val output = render(text = ¦)", language: .kotlin)
        let vararg = try lookup(kotlin + "val output = collect(\"one\", ¦)", language: .kotlin)
        try need(named?.candidates.count == 1 && named?.candidates.first?.parameter == "text: String"
            && vararg?.candidates.count == 1 && vararg?.candidates.first?.parameter == nil,
            "Kotlin respects a named argument and withholds positional guesses after vararg")
    }

    private static func verifyKotlinArgumentTemplateModel() throws {
        let declaration = """
        fun send(level: Int = 1, label: String, vararg tags: String, packet: Map<String, List<Int>>, done: () -> Unit = {}) {}
        """
        func fields(_ text: String) throws -> String? {
            try lookupCallParameters(text, language: .kotlin, includesArgumentTemplates: true)?
                .candidates.first?.argumentTemplate?.text
        }
        let expected = "label = <#label#>, packet = <#packet#>"
        try need(try fields(declaration + "\nfun run() {\n    send(¦)\n}") == expected,
            "Kotlin fills required named arguments after defaults and vararg and keeps nested types together")
        try need(try fields(declaration + "\nval output = send(¦)") == expected,
            "A direct call in a top-level initializer gets the same named values")
        for expression in ["other.send(¦)", "other.\n    send(¦)", "send(existing, ¦)",
                           "send(¦) { println(1) }", "send(¦) action@{}", "other./* selector */send(¦)"] {
            try need(try fields(declaration + "\nfun run() {\n    " + expression + "\n}") == nil,
                "Kotlin leaves a qualified, nonempty or trailing-lambda call untouched")
        }
        for draft in [
            "fun send(value: Int) {}\nfun run(send: () -> Unit) {\n    send(¦)\n}",
            "fun send(value: Int) {}\nfun run() {\n    val send = {}\n    send(¦)\n}",
            "fun send(value: Int) {}\nfun send(other: String) {}\nval output = send(¦)",
            "fun String.send(value: Int) = value\nval output = send(¦)",
            "fun send(value: Int = 1) {}\nval output = send(¦)",
        ] {
            try need(try fields(draft) == nil, "Kotlin leaves shadowed, overloaded, extension and all-optional calls untouched")
        }
        func localMethod(_ expression: String, extra: String = "", caller: String = "run()") -> String {
            """
            fun send(topLevel: Int) {}
            class Sample {
                \(declaration)
                \(extra)
                fun \(caller) {
                    \(expression)
                }
            }
            """
        }
        try need(try fields(localMethod("this.send(¦)")) == expected,
            "Explicit this chooses the current Kotlin class method and keeps its required named arguments")
        let method = try lookupCallParameters(localMethod("this.send(label = ¦)"), language: .kotlin)
        try need(method?.candidates.count == 1 && method?.candidates.first?.parameter == "label: String",
            "Signature help uses the method on this and highlights its written argument")
        for draft in [
            localMethod("other.send(¦)"),
            localMethod("this@Sample.send(¦)"),
            localMethod("within { this.send(¦) }"),
            localMethod("this.send(¦) { println(1) }"),
            localMethod("this.send(¦)", extra: "fun send(other: Int) {}"),
            localMethod("this.send(¦)", extra: "fun <T> send(other: T) {}"),
            localMethod("this.send(¦)", extra: "val send = {}"),
            localMethod("this.send(¦)", caller: "String.run()")
        ] {
            try need(try fields(draft) == nil, "An ambiguous receiver, trailing lambda, or conflicting declaration does not modify the draft")
        }
    }

    private static func verifyDartCallArgumentsModel() throws {
        let declaration = "void send(String label, {required Map<String, List<int>> packet, String note = 'one,two'}) {}"
        func read(_ draft: String, fields: Bool = false) throws -> EditorCallParameterQuery.Result? {
            try lookupCallParameters(draft, language: .dart, includesArgumentTemplates: fields)
        }
        let arguments = try read(declaration + "\nvoid run() { send('first', packet: {}); send(¦); }", fields: true)
        try need(arguments?.candidates.first?.argumentTemplate?.text == "<#label#>, packet: <#packet#>",
            "Dart fills positional and required named values while skipping an optional literal default")
        let positional = try read(declaration + "\nvoid run() { send(¦); }")
        let named = try read(declaration + "\nvoid run() { send('first', packet: ¦{}); }")
        try need(positional?.candidates.first?.parameter == "String label"
            && named?.candidates.first?.parameter == "required Map<String, List<int>> packet", "Dart labels resolve to the selected formal")
        let optional = "void send(String label, [num? level, List<int> values = const [1, 2]]) {}"
        try need(try read(optional + "\nvoid run() { send(¦); }", fields: true)?.candidates.first?.argumentTemplate?.text == "<#label#>",
            "Dart leaves optional positional values blank")
        for context in ["void run() { client.send(¦); }", "void run() { client.\n    send(¦); }",
                        "void run(void Function() send) { send(¦); }", "void run() { final send = () {}; send(¦); }",
                        "void run() { send(int value) {} send(¦); }", "void run() { send('label', ¦); }",
                        "class Sample { void run() { send(¦); } }"] {
            try need(try read(declaration + "\n" + context, fields: true)?.candidates.first?.argumentTemplate == nil,
                "Dart leaves a shadowed, scoped, qualified, or nonempty call unchanged")
        }
        try need(try read(declaration + "\nvoid send(int other) {}\nvoid run() { send(¦); }", fields: true) == nil,
            "Dart leaves duplicate declarations unchanged")
        let method = "\nclass Sample { void send(int value) {} }\nvoid run() { send(¦); }"
        try need(try read(method)?.candidates.isEmpty != false, "Dart does not use a class method for a top-level call")
        try need(try read(declaration + method)?.candidates.map(\.parameter) == ["String label"],
            "A same-named Dart method does not hide the top-level signature")
        let explicit = """
        class Queue {
          void send(int count, {required String route}) {}
          void run() { this.send(3, route: ¦'ready'); }
        }
        """
        let member = try read(declaration + "\n" + explicit)
        try need(member?.candidates.count == 1 && member?.candidates.first?.parameter == "required String route"
            && member?.candidates.first?.entry.depth == 1, "Dart uses the direct instance declaration for an explicit this call")
        let emptyMember = explicit.replacingOccurrences(of: "3, route: ¦'ready'", with: "¦")
        let memberTemplate = try read(declaration + "\n" + emptyMember, fields: true)?.candidates.first?.argumentTemplate
        try need(memberTemplate?.text == "<#count#>, route: <#route#>",
            "Dart fills required arguments from the direct instance declaration, independently of a same-named free function")
        for draft in [explicit,
                      emptyMember.replacingOccurrences(of: "this.send(¦)", with: "this.send = replacement; this.send(¦)"),
                      emptyMember.replacingOccurrences(of: "void run", with: "void send(double value) {}\n  void run")] {
            try need(try read(draft, fields: true)?.candidates.isEmpty != false,
                "A nonempty, rebound or ambiguous Dart member call cannot add fields")
        }
        for draft in [
            explicit.replacingOccurrences(of: "this.send", with: "other.send"),
            explicit.replacingOccurrences(of: "this.send", with: "this..send"),
            explicit.replacingOccurrences(of: "void run", with: "static\n  void run"),
            explicit.replacingOccurrences(of: "void send", with: "static\n  void send"),
            "class Base { void send(int count) {} }\nclass Queue extends Base { void run() { this.send(¦); } }",
            "extension Queue on String { void send(int count) {}\n void run() { this.send(¦); } }"
        ] {
            try need(try read(draft)?.candidates.isEmpty != false,
                "Dart leaves static, inherited, extension and unsupported receiver calls outside the instance hint")
            try need(try read(draft, fields: true)?.candidates.isEmpty != false,
                "Unsupported Dart receivers cannot insert argument fields")
        }
    }

    private static func verifyGoCallParameterModel() throws {
        let declarations = """
        package sample
        func send(path string, options map[string][]int) {}
        func (owner queue) send(count int) {}
        func copyRows(first, last int, labels ...string) {}
        func convert[T any](values []T) {}
        func init() {}

        """
        func lookup(_ call: String) throws -> EditorCallParameterQuery.Result? {
            try lookupCallParameters(declarations + "func test() { " + call + " }", language: .go)
        }
        let two = try lookup(#"send("a,b", map[string][]int{"one": {1, 2¦}})"#)
        try need(two?.argument == 2 && two?.candidates.count == 1 && two?.candidates.first?.parameter == "options map[string][]int",
            "Go skips nested literal commas and separates free functions from receiver methods")
        let grouped = try lookup("copyRows(1, ¦)")
        let repeated = try lookup(#"copyRows(1, 10, "A", ¦)"#)
        let expanded = try lookup("copyRows(1, 10, labels...¦)")
        let invalidSpread = try lookup("copyRows(parts...¦)")
        try need(grouped?.candidates.first?.parameter == "last int"
            && repeated?.candidates.first?.parameter == "labels ...string"
            && expanded?.candidates.first?.parameter == "labels ...string"
            && invalidSpread?.candidates.first?.parameter == nil, "Go handles grouped and variadic parameter positions")
        let generic = try lookup("convert(¦)")
        try need(generic?.candidates.first?.signature == "convert[T any](values []T)"
            && generic?.candidates.first?.parameter == "values []T", "Go shows generic constraints and highlights the ordinary argument")
        for expression in ["owner.send(¦)", "convert[int](¦)", "init(¦)"] {
            let unavailable = try lookup(expression)
            try need(unavailable == nil || unavailable?.candidates.isEmpty == true,
                "Go does not infer a receiver method, type instantiation or init call")
        }
        func template(_ source: String) throws -> EditorArgumentTemplate? {
            try lookupCallParameters(source, language: .go, includesArgumentTemplates: true)?.candidates.first?.argumentTemplate
        }
        let fields = try template(declarations + "func run() { copyRows( ¦ ) }")
        try need(fields?.language == .go && fields?.text == "<#first#>, <#last#>",
            "Go inserts every required name in a group and omits optional variadic arguments")
        try need(try template(declarations + "func run() { send(¦) }")?.text == "<#path#>, <#options#>",
            "Go inserts named positions with container types and ignores receiver methods of the same name")
        try need(try template(declarations + "func run() { convert(¦) }")?.text == "<#values#>",
            "Go fills only the named runtime parameters of a generic declaration")
        try need(try template("""
            package sample
            func collect[
                K comparable,
                V ~int | ~string,
            ](key K, value V, more ...V) {}
            func run() { collect(¦) }
            """)?.text == "<#key#>, <#value#>", "Go accepts a bounded multiline list of plain constraints")
        let methods = """
        package sample
        type Report struct {}
        func (r *Report) save(first, last int, labels ...string) {}
        func (Other) save(name string) {}

        """
        let receiver = methods + "func (r *Report) run() { r.other(); r.save(¦) }"
        let receiverHint = try lookupCallParameters(receiver, language: .go)
        try need(try template(receiver)?.text == "<#first#>, <#last#>",
            "Go fills the required arguments of a checked receiver method")
        try need(receiverHint?.candidates.first?.parameter == "first",
            "Go points to the first declared name in the method's grouped parameters")
        for example in [
            declarations + "func send(count int) {}\nfunc run() { send(¦) }",
            declarations + "func run() { owner.send(¦) }",
            declarations + "func run() { copyRows(1, ¦) }",
            declarations + "func run(convert func(string)) { convert(¦) }",
            declarations + "func run() { convert := other; convert(¦) }",
            "package sample\nfunc broken[T, T any](value T) {}\nfunc run() { broken(¦) }",
            "package sample\nfunc broken[T, U](value T) {}\nfunc run() { broken(¦) }",
            "package sample\nfunc broken[T for](value T) {}\nfunc run() { broken(¦) }",
            "package sample\nfunc only(int, string) {}\nfunc run() { only(¦) }",
            "package sample\nfunc only(names ...string) {}\nfunc run() { only(¦) }",
            "package sample\nfunc only(value /* comment */ string) {}\nfunc run() { only(¦) }",
            methods + "func (r *Report) run() { if ready { r := Other{}; r.save(¦) } }",
            methods + "func (r *Report) run() { other.r.save(¦) }",
            methods + "func (r *Report) run() { other. /* comment */\n r.save(¦) }",
            methods + "func (r Report) save(other string) {}\nfunc (r *Report) run() { r.save(¦) }",
            "package sample\ntype Report[T any] struct {}\nfunc (r Report[T]) save(value T) {}\nfunc (r Report[T]) run() { r.save(¦) }"
        ] {
            try need(try template(example) == nil, "Ambiguous, qualified, nonempty or unnamed Go calls do not offer fields")
        }
    }

    private static func verifyRustCallParameterModel() throws {
        let declarations = """
        fn send((left, right): (i32, i32), label: &str) {}
        fn transform(call: Callback, retries: usize) {}
        fn receive(entries: Vec<(i32, i32)>, limit: usize) {}
        fn parse<T>(value: T) {}
        struct Remote;
        impl Remote {
            fn send(label: usize) {}
        }

        """
        func lookup(_ body: String) throws -> EditorCallParameterQuery.Result? {
            try lookupCallParameters(declarations + body, language: .rust)
        }
        let tuple = try lookup("fn run() { send((1, 2), ¦); }")
        let string = try lookup(##"fn run() { send((1, 2), r#"(x, ¦y)"#); }"##)
        try need(tuple?.argument == 2 && tuple?.candidates.count == 1
            && tuple?.candidates.first?.parameter == "label: &str" && string?.candidates.first?.parameter == "label: &str",
            "Rust skips tuple and raw string punctuation and excludes associated methods")
        let closure = try lookup("fn run() { transform(|a, b| a + b, ¦); }")
        let generic = try lookup("fn run() { receive(entries, ¦); }")
        try need(closure?.candidates.count == 1 && closure?.argument == nil && closure?.candidates.first?.parameter == nil
            && generic?.candidates.first?.signature.contains("Vec<(i32, i32)>") == true
            && generic?.candidates.first?.parameter == nil, "Rust keeps the declaration while withholding an uncertain parameter")
        let module = try lookup("""
        mod module {
            fn send(local: bool) {}
            fn run() { send(¦); }
        }
        """)
        try need(module?.candidates.count == 1 && module?.candidates.first?.parameter == "local: bool",
            "Rust resolves candidates inside the same recognized module")
        for expression in ["Remote::send(¦)", "remote.send(¦)", "send!(¦)", "parse::<i32>(¦)"] {
            let unavailable = try lookup("fn run() { " + expression + "; }")
            try need(unavailable == nil || unavailable?.candidates.isEmpty == true,
                "Rust does not offer a local candidate for method, macro or generic paths")
        }
        func template(_ code: String) throws -> String? {
            try lookupCallParameters(code, language: .rust, includesArgumentTemplates: true)?.candidates.first?.argumentTemplate?.text
        }
        let parameterFields = "fn transmit(mut label: &str, packet: [u8; 4]) {}\nfn run() { transmit(¦); }"
        try need(try template(parameterFields) == "<#label#>, <#packet#>", "Rust plain bindings provide positional fields")
        try need(try template(declarations + "mod local {\n    fn send(label: &str) {}\n    fn run() { send(¦); }\n}") == "<#label#>",
            "Rust only considers the local function and excludes other modules and associated methods")
        for example in ["send(¦)", "receive(¦)", "Remote::send(¦)", "send!(¦)", "transform(callback, ¦)"] {
            try need(try template(declarations + "fn run() { " + example + "; }") == nil,
                "Pattern, generic, qualified, macro and nonempty calls cannot fill fields")
        }
        let repeated = "fn f(value: i32) {}\nfn f(other: i32) {}\nfn run() { f(¦); }"
        try need(try template(repeated) == nil, "Two visible Rust declarations cannot supply fields")
        try verifyRustReceiverDeclarationModel()
    }

    private static func verifyRustReceiverDeclarationModel() throws {
        func declarations(in marked: String) throws -> [Int]? {
            let input = marked as NSString
            let marker = input.range(of: "¦")
            guard marker.location != NSNotFound else { throw Failure(stage: "Rust receiver caret") }
            let draft = input.replacingCharacters(in: marker, with: "")
            let source = draft as NSString, lines = EditorLineIndex(draft)
            let syntax = TextSyntax.color(draft, language: .rust)
            guard case .tokens(let tokens) = syntax,
                  let member = EditorCodeNameSearch.identifier(in: source, at: r(marker.location), language: .rust) else {
                throw Failure(stage: "Rust receiver tokens")
            }
            let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .rust, lines: lines,
                preparedDelimiters: EditorDelimiterWalk.capture(in: draft, syntax: syntax, language: .rust,
                    cancelled: { false }), cancelled: { false })
            return outline.receiverDeclarations(for: member, in: source, lines: lines, language: .rust, tokens: tokens)?.map(\.offset)
        }
        let local = "fn render(&self, width: usize) {}"
        func implementation(_ statement: String, member: String = "fn render(&self, width: usize) {}",
                            caller: String = "fn draw(&mut self)", header: String = "impl Canvas") -> String {
            """
            // A Unicode coordinate check: 🎨
            fn render(global: i32) {}
            struct Other;
            impl Other {
                fn render(&self, unrelated: bool) {}
            }
            struct Canvas;
            \(header) {
                \(member)
                \(caller) {
                    \(statement)
                }
            }
            """
        }
        let direct = implementation("self /* receiver */ . ren¦der(12);")
        let target = (direct as NSString).range(of: local).location
        try need(try declarations(in: direct) == [target], "Rust self jumps to the exact method in its own impl")
        let consuming = implementation("self.ren¦der(12);", member: "fn render(self, value: usize) {}", caller: "fn draw(self)")
        try need(try declarations(in: consuming) == [(consuming as NSString).range(of: "fn render(self, value").location],
            "Rust self accepts a direct by-value receiver")
        try need(try declarations(in: implementation("other.ren¦der(12);")) == nil,
            "Rust leaves ordinary name lookup available for other receivers")
        for statement in [
            "macro_call! { self.ren¦der(12); }", "if enabled { self.ren¦der(12); }", "self.ren¦der::<u32>(12);",
            "self.r#ren¦der(12);", "let field = self.ren¦der;", "// self.ren¦der(12);",
            #"let text = "self.ren¦der(12)";"#, "self.ren¦der(12); if unfinished {",
        ] {
            try need(try declarations(in: implementation(statement))?.isEmpty == true,
                "Rust refuses a nested, opaque or unsupported call instead of guessing")
        }
        let call = "self.ren¦der(12);"
        let ordinary = implementation(call)
        let blocked = [
            implementation(call, member: "fn render(value: usize) {}"),
            implementation(call, member: "fn render(self: Box<Self>, value: usize) {}"),
            implementation(call, member: local + "\n    fn render(self, duplicate: usize) {}"),
            implementation(call, caller: "fn draw()"),
            implementation(call, header: "impl Paint for Canvas"),
            implementation(call, header: "impl Canvas<T>"),
            implementation(call, header: "#[cfg(feature = \"off\")]\nimpl Canvas"),
            implementation(call, member: "#[cfg(feature = \"off\")]\n    " + local),
            implementation("#[cfg(feature = \"off\")] " + call),
            "#![cfg(feature = \"off\")]\n" + ordinary,
            "macro_rules! wrap { () => {\n" + ordinary + "\n}; }",
            implementation(call, member: "generate_methods!();\n    " + local),
        ]
        for draft in blocked {
            try need(try declarations(in: draft)?.isEmpty == true,
                "Rust refuses an unproven, conditional, macro, trait or ambiguous declaration")
        }
    }

    private static func verifyJavaCallParameterModel() throws {
        let siblings = """
        class Other {
            void deliver(boolean outside) {}
        }
        """
        let methods = """
            void deliver(final String path, Map<String, List<Integer>> options, String... notes) {}
            void save(int count) {}
            void save(String name) {}
            void receive(Sample this, int count) {}
            void annotate(@Named int count) {}
        """
        func method(_ call: String, templates: Bool = false) throws -> EditorCallParameterQuery.Result? {
            let draft = siblings + "\nclass Sample {\n" + methods + "\n    void run() {\n" + call + "\n    }\n}"
            return try lookupCallParameters(draft, language: .java, includesArgumentTemplates: templates)
        }
        let selected = try method(#"this.deliver("a,b", ¦);"#)
        try need(selected?.candidates.count == 1 && selected?.argument == 2
            && selected?.candidates.first?.parameter == "Map<String, List<Integer>> options",
            "Java Call Parameters binds this to a same-class method and keeps nested type arguments together")
        let variadic = try method(#"deliver("here", values, "extra", ¦);"#)
        try need(variadic?.argument == 4 && variadic?.candidates.first?.parameter == "String... notes",
            "Java maps extra values to the trailing varargs parameter")
        let receiver = try method("receive(¦);")
        try need(receiver?.candidates.first?.parameter == "int count", "Java does not count an explicit receiver as an argument")
        let bound = try method("this.deliver(¦);", templates: true)
        try need(bound?.candidates.first?.argumentTemplate?.language == .java
            && bound?.candidates.first?.argumentTemplate?.text == "<#path#>, <#options#>",
            "Java fills the two required arguments and leaves varargs optional")
        try need(try method("save(¦);")?.candidates.count == 2, "Java displays both same-class overloads")
        let manyParameters = (0..<24).map { "String unusuallyLongParameterName\($0)" }.joined(separator: ", ")
        let distantOverload = "class Example {\n    void save(int value) {}\n    void save(\(manyParameters)) {}\n    void run() { save(¦); }\n}"
        let bounded = try lookupCallParameters(distantOverload, language: .java, includesArgumentTemplates: true)
        try need(bounded?.candidates.first?.argumentTemplate == nil,
            "A known overload outside the signature display limit still blocks fields")
        for expression in ["save(¦);", "receive(¦);", "annotate(¦);", "deliver(already, ¦);"] {
            try need(try method(expression, templates: true)?.candidates.first?.argumentTemplate == nil,
                "Java skips fields for overloads, explicit receivers, annotated parameters and nonempty calls")
        }
        for expression in ["other.deliver(¦);", "super.deliver(¦);", "Sample.this.deliver(¦);",
            "other./* qualifier */deliver(¦);", "new deliver(¦);", "new Runnable() { void run() { this.deliver(¦); } };"
        ] {
            let absent = try method(expression)
            try need(absent == nil || absent?.candidates.isEmpty == true,
                "Java declines unresolved receivers, constructor calls and anonymous-class bodies")
        }
    }

    private static func verifyCSharpCallParameterModel() throws {
        let members = """
                void Publish(string path, ref int counter, Dictionary<string, List<int>> options, bool durable = false, params string[] tags) {}
                void Set(int value) {}
                void Set(string value) {}
                void Read(out int result, ref readonly int source) { result = 0; }
                static void Record(int value) {}
                void Keyword(string @event) {}
        """
        func method(_ call: String, caller: String = "void Run()", templates: Bool = false) throws -> EditorCallParameterQuery.Result? {
            let draft = """
            namespace Generated {
                class Other {
                    void Publish(bool outside) {}
                }
                class Example {
            \(members)
                    \(caller) {
            \(call)
                    }
                }
            }
            """
            return try lookupCallParameters(draft, language: .csharp, includesArgumentTemplates: templates)
        }
        let checked = try method(#"this.Publish("a,b", ref counter, options: ¦);"#)
        try need(checked?.candidates.count == 1 && checked?.argument == 3
            && checked?.candidates.first?.parameter == "Dictionary<string, List<int>> options",
            "C# respects the enclosing type and named generic parameter")
        let template = try method("Publish(¦);", templates: true)?.candidates.first?.argumentTemplate
        try need(template?.language == .csharp && template?.text == "path: <#path#>, counter: ref <#counter#>, options: <#options#>",
            "C# inserts required editable fields with the ref modifier")
        let output = try method("this.Read(¦);", templates: true)?.candidates.first?.argumentTemplate
        try need(output?.text == "result: out <#result#>, source: in <#source#>", "C# preserves out and ref readonly passing")
        let escaped = try method("Keyword(@event: ¦);")
        try need(escaped?.candidates.first?.parameter == "string @event", "C# recognizes a verbatim named argument")
        let variadic = try method(#"Publish("a", ref counter, options, true, "first", ¦);"#)
        try need(variadic?.candidates.first?.parameter == "params string[] tags", "C# highlights the trailing params parameter")
        try need(try method("Set(¦);")?.candidates.count == 2, "C# shows same-type overloads")
        try need(try method("Set(¦);", templates: true)?.candidates.first?.argumentTemplate == nil, "C# leaves an overload choice to the user")
        try need(try method("Record(¦);", caller: "static void Run()", templates: true)?.candidates.first?.argumentTemplate?.text == "value: <#value#>",
            "C# recognizes a direct static method from a static caller")
        for expression in ["other.Publish(¦);", "base.Publish(¦);", "new Publish(¦);", "this.Record(¦);",
            "Action Publish = () => {};\nPublish(¦);", "void Publish() {}\nPublish(¦);"] {
            let result = try method(expression, templates: true)
            try need(result?.candidates.first?.argumentTemplate == nil, "C# declines unresolved receivers and shadowed calls")
        }
        try need(try method("Publish(¦);", caller: "void Run(Action Publish)", templates: true)?.candidates.first?.argumentTemplate == nil,
            "C# declines a caller parameter that shadows a method")
        try need(try method("Publish(¦);", caller: "static void Run()", templates: true)?.candidates.first?.argumentTemplate == nil,
            "C# declines an instance method from a static caller")

        func construct(_ call: String, declarations: String = "public Ticket(string path, int attempts = 2, params string[] extras) {}",
                       header: String = "public sealed class Ticket", prefix: String = "", templates: Bool = false) throws
            -> EditorCallParameterQuery.Result? {
            let draft = """
            \(prefix)
            namespace Generated {
                \(header) {
                    \(declarations)
                }
                class Caller {
                    static void Run() {
                        \(call)
                    }
                }
            }
            """
            return try lookupCallParameters(draft, language: .csharp, includesArgumentTemplates: templates)
        }
        let construction = try construct(#"var ticket = new Ticket("draft", attempts: ¦);"#)
        try need(construction?.argument == 2 && construction?.candidates.count == 1
            && construction?.candidates.first?.signature == "Ticket(string path, int attempts = 2, params string[] extras)"
            && construction?.candidates.first?.parameter == "int attempts = 2",
            "C# construction reports the checked public signature and named parameter")
        let fresh = try construct("var old = new Ticket(\"old\");\nvar ticket = new Ticket(¦);", templates: true)
        try need(fresh?.candidates.first?.argumentTemplate?.text == "path: <#path#>",
            "C# constructor insertion leaves out optional parameters and params")
        for call in ["var item = new Other.Ticket(¦);", "Ticket item = new(¦);", "var item = new Ticket<int>(¦);"] {
            try need(try construct(call, templates: true)?.candidates.isEmpty != false,
                "C# resolved a qualified, inferred or generic type without its declaration")
        }
        let direct = "var item = new Ticket(¦);"
        for declaration in ["private Ticket(string path) {}", "public Ticket(string path) {}\npublic Ticket(int count) {}"] {
            try need(try construct(direct, declarations: declaration, templates: true)?.candidates.isEmpty != false,
                "C# chose a nonpublic or ambiguous constructor")
        }
        for header in ["abstract class Ticket", "partial class Ticket", "class Ticket : Base"] {
            try need(try construct(direct, header: header, templates: true)?.candidates.isEmpty != false,
                "C# inferred a constructor from an unresolved type")
        }
        try need(try construct(direct, prefix: "using Ticket = Other.Ticket;", templates: true)?.candidates.isEmpty != false,
            "C# chose a constructor despite a conflicting alias")
        try need(try construct(direct, prefix: "#if DEBUG\n#endif", templates: true)?.candidates.isEmpty != false,
            "C# assumed the active compile conditions")
    }

    private static func verifyCFamilyCallParameterModel() throws {
        let code = """
        int send(int count, const char *name) { return count; }
        int logValues(int level, ...) { return level; }
        int ready(void) { return 1; }
        """
        func c(_ call: String) throws -> EditorCallParameterQuery.Result? {
            try lookupCallParameters(code + "\nint run(void) { return " + call + "; }", language: .c)
        }
        let named = try c(#"send((1,2), ¦)"#)
        let rest = try c("logValues(1, 2, 3, ¦)")
        let noArguments = try c("ready(¦)")
        try need(named?.argument == 2 && named?.candidates.first?.parameter == "const char *name"
            && rest?.argument == 4 && rest?.candidates.first?.parameter == "..."
            && noArguments?.candidates.count == 1 && noArguments?.candidates.first?.parameter == nil,
            "C uses direct arguments, skips nested commas, and recognizes void and variadic declarations")
        for expression in ["other.send(¦)", "other->send(¦)", "process::send(¦)"] {
            let member = try c(expression)
            try need(member == nil || member?.candidates.isEmpty == true, "C-family member syntax is not a local free function call")
        }
        let cpp = try lookupCallParameters("""
        int update(std::pair<int, int> key, bool flag) { return flag; }
        namespace Other {
            int update(int value, int priority) { return value; }
        }
        int run() { return update(key, ¦); }
        """, language: .cpp)
        try need(cpp?.argument == 2 && cpp?.candidates.count == 1
            && cpp?.candidates.first?.signature.contains("std::pair<int, int>") == true
            && cpp?.candidates.first?.parameter == nil,
            "C++ keeps a clear free definition while withholding an uncertain template parameter")

        func fields(_ draft: String, for language: TextSyntaxLanguage = .cpp) throws -> String? {
            try lookupCallParameters(draft, language: language, includesArgumentTemplates: true)?.candidates.first?.argumentTemplate?.text
        }
        let direct = "int writeValues(const char *name, int (&values)[2]) { return 1; }"
        let simple = "int writeValues(const char *name, int values[2], int flags = 1, ...) { return flags; }"
        let call = "\nint run() { writeValues(\"old\", ptr); return writeValues(¦); }"
        try need(try fields(simple + call) == "<#name#>, <#values#>"
            && fields(simple + call, for: .objectiveCPP) == "<#name#>, <#values#>"
            && fields("int send(id object, const char *name) { return 1; }\nint run(void) { return send(¦); }", for: .objectiveC)
                == "<#object#>, <#name#>", "C-family arguments follow the checked declaration and omit defaults and varargs")
        for unresolved in [direct + call, simple + call.replacingOccurrences(of: "return writeValues(¦)", with: "int writeValues(¦)"),
                           simple + call.replacingOccurrences(of: "return writeValues(¦)", with: "return member->writeValues(¦)"),
                           "#if OPTION\n" + simple + "\n#endif" + call,
                           "int writeValues(char *name);\n" + simple + call,
                           "int writeValues(int name) { return name; }\n" + simple + call,
                           "#define writeValues useOther\n" + simple + call] {
            try need(try fields(unresolved) == nil, "An ambiguous declaration, scope, macro or parameter never supplies editable arguments")
        }
    }

    private static func verifyJavaScriptCallParameterModel() throws {
        let javascript = #"""
        export async function $send(path, options = { retries: 1 }, ...notes) {}
        function prepare() {
          function $send(local) {}
        }
        const ratio = (8 + 4) / 2;
        if (enabled) /[(,)]/u.test(path);

        """#
        func lookup(_ call: String) throws -> EditorCallParameterQuery.Result? {
            try lookupCallParameters(javascript + call, language: .javascript)
        }
        let direct = try lookup(#"$send(/[({,})]/u, { retries: [1, 2¦] })"#)
        let rest = try lookup(#"$send("one", {}, "hello", ¦)"#)
        let spread = try lookup("$send(/* expanded */ ...inputs, ¦)")
        try need(direct?.argument == 2 && direct?.candidates.count == 1 && direct?.candidates.first?.parameter == "options = { retries: 1 }",
            "JavaScript finds the direct declaration without counting regex or nested literal commas")
        try need(rest?.argument == 4 && rest?.candidates.first?.parameter == "...notes"
            && spread?.argument == nil && spread?.candidates.count == 1 && spread?.candidates.first?.parameter == nil,
            "JavaScript handles declared rest and withholds ordinal after a spread")
        for call in ["owner. /* keep the qualifier */ $send(¦)", "owner?.\n$send(¦)", "new /* Constructor */ $send(¦)",
                     "class X { $send(¦other) /* class method */ {} }",
                     "const widget = <View />; $send(¦)", "const template = `value ${test}`; $send(¦)"] {
            let unavailable = try lookup(call)
            try need(unavailable?.candidates.isEmpty != false, "Script member, constructor or unsupported lexical context")
        }
        let typed = try lookupCallParameters("""
        function open(this: Store, path: string, attempts?: number) {}
        open("one", ¦);
        """, language: .typescript)
        let generic = try lookupCallParameters("""
        function inspect(value: Map<string, number>, label: string) {}
        inspect(items, ¦);
        """, language: .typescript)
        try need(typed?.argument == 2 && typed?.candidates.first?.parameter == "attempts?: number",
            "TypeScript this parameters do not count as passed arguments")
        try need(generic?.argument == 2 && generic?.candidates.first?.signature.contains("Map<string, number>") == true
            && generic?.candidates.first?.parameter == nil, "TypeScript preserves the signature when generic separators are uncertain")
        func template(_ code: String, for language: TextSyntaxLanguage) throws -> EditorArgumentTemplate? {
            try lookupCallParameters(code, language: language, includesArgumentTemplates: true)?.candidates.first?.argumentTemplate
        }
        let named = try template("function $send(path, options = { retries: 1 }, ...notes) {}\n$send(¦);", for: .javascript)
        let typedFields = try template("function read(this: Store, path: string, attempts?: number) {}\nread(¦);", for: .typescript)
        let defaultBefore = try template("function send(style = 'light', path: string) {}\nsend(¦);", for: .typescript)
        let callback = try template("function send(done: () => void, path: string) {}\nsend(¦);", for: .typescript)
        try need(named?.text == "<#path#>", "JavaScript fields omit trailing defaults and rest")
        try need(typedFields?.text == "<#path#>", "TypeScript fields skip this and trailing optional parameters")
        try need(defaultBefore?.text == "<#style#>, <#path#>", "Script fields retain earlier defaults")
        try need(callback?.text == "<#done#>, <#path#>", "A TypeScript function-type parameter keeps its argument slot")
        for code in [
            "function send({ x }, label) {}\nsend(¦);",
            "function send(path /* comment */, label) {}\nsend(¦);",
            "function send(path) {}\nfunction send(label) {}\nsend(¦);",
            "function send(path = 'default') {}\nsend(¦);",
            "function send(path) {}\nowner.send(¦);",
            "function send(path) {}\nsend(path¦);",
        ] {
            try need(try template(code, for: .javascript) == nil, "Script fields require one direct, named and empty call")
        }

        let reader = """
        class Reader {
          constructor(path, options = { retries: 1 }, ...extras) {}
          reset() {}
        }

        """
        let constructor = try lookupCallParameters(reader + "new Reader('example', ¦);", language: .javascript)
        try need(constructor?.argument == 2 && constructor?.candidates.count == 1
            && constructor?.candidates.first?.parameter == "options = { retries: 1 }",
            "JavaScript constructor shows its own signature and active parameter")
        let newReader = try template(reader + "new /* chosen class */ Reader(¦);", for: .javascript)
        try need(newReader?.text == "<#path#>", "JavaScript constructor keeps only required fields")
        let asset = try template("""
        export class Asset {
          public constructor(public path: string, readonly tries?: number) {}
        }
        const item = new Asset(¦);
        """, for: .typescript)
        try need(asset?.text == "<#path#>", "TypeScript constructor strips parameter property modifiers from insertion")
        for code in [
            reader + "new Store.Reader(¦);",
            reader + "Reader = another; new Reader(¦);",
            reader + "function open(Reader) { return new Reader(¦); }",
            "class Reader extends Base { constructor(path) {} }\nnew Reader(¦);",
            "class Reader { private constructor(path: string) {} }\nnew Reader(¦);",
            "class Reader { constructor(path: string); constructor(path: string) {} }\nnew Reader(¦);",
            "@decorate\nclass Reader { constructor(path: string) {} }\nnew Reader(¦);"
        ] {
            let unavailable = try lookupCallParameters(code, language: .typescript, includesArgumentTemplates: true)
            try need(unavailable?.candidates.isEmpty != false, "Unresolved or ambiguous script constructor")
        }

        let typedScopes = #"""
        export class Reader extends Library.Reader {
          current = /[{}]/u;
        }
        interface Item {
          value: string;
        }
        export function read(path: string): Promise<ReadonlyArray<Library.Item[]>> | undefined {
          const regex = /[}{()]/;
          function inner() {
            return path;
          }
          return undefined;
        }
        type Layout = {
          body: string;
        };
        declare function bodyless(): { value: string };
        """#
        let lines = EditorLineIndex(typedScopes)
        let syntax = TextSyntax.color(typedScopes, language: .typescript)
        guard let scriptPairs = EditorDelimiterWalk.capture(in: typedScopes, syntax: syntax, language: .typescript, cancelled: { false })
        else { throw Failure(stage: "Capture TypeScript pairs") }
        let scriptOutline = EditorDocumentOutline.prepare(text: typedScopes, syntax: syntax, language: .typescript,
            lines: lines, preparedDelimiters: scriptPairs, cancelled: { false })
        let caret = (typedScopes as NSString).range(of: "return path").location
        let regex = (typedScopes as NSString).range(of: "/[}{()]/")
        try need(scriptOutline.scopes.map(\.entry.title) == ["Reader", "Item", "read", "inner"]
            && scriptOutline.scrolledScopes(at: caret, onLine: 10).map(\.title) == ["read", "inner"]
            && !scriptPairs.pairs.contains(where: { NSLocationInRange($0.opening, regex) || NSLocationInRange($0.closing, regex) }),
            "TypeScript scopes follow actual declaration bodies and ignore regular expressions")
        let folding = EditorFoldIndex(scriptPairs.pairs, scopes: scriptOutline.scopes, lines: lines, text: typedScopes)
        try need(scriptOutline.scopes.allSatisfy { folding.block(for: $0, lines: lines) != nil },
            "Checked script declarations point to the same native folds")
        let unsafeScope = "function before() {\n  return 1;\n}\nconst view = <Panel />;"
        try need(EditorDocumentOutline.prepare(text: unsafeScope, syntax: TextSyntax.color(unsafeScope, language: .javascript),
            language: .javascript, lines: .init(unsafeScope), cancelled: { false }).scopes.isEmpty,
            "JSX ambiguity withholds checked script scopes")
    }

    private static func verifyDelimitedColumnMoveModel() throws {
        let csv = "title,description,tag\r\n\"A, B\",\"line 1\r\nline 2\r\n😀\",\"quoted \"\"value\"\"\"\r\nsecond,,last"
        let movedCSV = "description,tag,title\r\n\"line 1\r\nline 2\r\n😀\",\"quoted \"\"value\"\"\",\"A, B\"\r\n,last,second"
        let source = csv as NSString
        let address = source.range(of: "A, B")
        guard case .available(let plan)? = EditorDelimitedPreview.prepareColumnMove(csv, delimiter: .comma, selection: address,
                 cancelled: { false }),
              case .replacement(let moved)? = plan.move(to: 2, cancelled: { false }) else {
            throw Failure(stage: "CSV column move could not prepare the quoted fixture")
        }
        try need(plan.address.name == "A2" && plan.headingValues == ["title", "description", "tag"]
            && moved.text.utf16.elementsEqual(movedCSV.utf16)
            && (moved.text as NSString).substring(with: moved.selection) == "A, B",
            "Column move preserves quoted line endings, escaped quotes, empty fields and the selection")
        let tsv = "first\t\"literal\"\tend\n😀\t  value \tlast\n"
        let tsvSelection = (tsv as NSString).range(of: "  value ")
        guard case .available(let tabular)? = EditorDelimitedPreview.prepareColumnMove(tsv, delimiter: .tab, selection: tsvSelection,
                 cancelled: { false }),
              case .replacement(let reformatted)? = tabular.move(to: 0, cancelled: { false }) else {
            throw Failure(stage: "TSV column move could not prepare its literal fixture")
        }
        try need(reformatted.text.utf16.elementsEqual("\"literal\"\tfirst\tend\n  value \t😀\tlast\n".utf16)
            && (reformatted.text as NSString).substring(with: reformatted.selection) == "  value ",
            "Moving a TSV column preserves spaces and literal quotes")
        let uneven = EditorDelimitedPreview.prepareColumnMove("a,b\nonly", delimiter: .comma, selection: r(0), cancelled: { false })
        let malformed = EditorDelimitedPreview.prepareColumnMove("a,b\n\"open", delimiter: .comma, selection: r(0), cancelled: { false })
        let spanning = EditorDelimitedPreview.prepareColumnMove(csv, delimiter: .comma, selection: r(0, 8), cancelled: { false })
        guard case .unavailable? = uneven, case .unavailable? = malformed, case .unavailable? = spanning else {
            throw Failure(stage: "Column move should refuse uneven, incomplete and multi-cell input")
        }
        try need(plan.move(to: 2, cancelled: { true }) == nil, "A stopped column move never prepares an edit")
    }

    private static func verifyDelimitedColumnEditModel() throws {
        func edit(_ command: EditorDelimitedPreview.ColumnCommand, _ draft: String, at selection: NSRange,
                  delimiter: EditorDelimitedPreview.Delimiter = .comma) throws -> EditorIndentationReplacement {
            guard case .replacement(let replacement)? = EditorDelimitedPreview.editColumn(command, in: draft,
                delimiter: delimiter, selection: selection, cancelled: { false }) else {
                throw Failure(stage: "delimited-column-edit-refused")
            }
            try need(replacement.range == r(0, draft.utf16.count), "delimited-column-edit-replaces-one-draft-range")
            return replacement
        }
        let csv = "Name,Note\r\n🧭,\"first\r\nsecond \"\"quote\"\"\"\nlast,"
        let selection = (csv as NSString).range(of: "second")
        let copy = try edit(.duplicate, csv, at: selection)
        try need(copy.text == "Name,Note,Note\r\n🧭,\"first\r\nsecond \"\"quote\"\"\",\"first\r\nsecond \"\"quote\"\"\"\nlast,,"
            && copy.selection == (copy.text as NSString).range(of: "second", options: .backwards),
            "delimited-column-duplicates-raw-csv-and-retains-utf16-selection")
        let before = try edit(.insertBefore, "a,b\r\nx,y", at: r(7))
        let after = try edit(.insertAfter, "a,b\r\nx,y", at: r(7))
        try need(before.text == "a,,b\r\nx,,y" && before.selection == r(8)
            && after.text == "a,b,\r\nx,y," && after.selection == r(10), "delimited-column-inserts-blank-cells")

        let tsv = "First\tNote\tTail\n😀\t  literal \"\t\nNext\t\"value\"\tlast"
        let removed = try edit(.remove, tsv, at: r(2), delimiter: .tab)
        try need(removed.text == "Note\tTail\n  literal \"\t\n\"value\"\tlast" && removed.selection == r(0),
            "delimited-column-deletion-keeps-literal-tsv-and-empty-fields")

        for (draft, range) in [("only", r(0)), ("a,b\nonly", r(0)), ("a,b\n\"open", r(0)),
                               ("a,b\nx,y", r(0, 3)), ("a,b\nx,", r(0))] {
            guard case .unavailable? = EditorDelimitedPreview.editColumn(.remove, in: draft,
                delimiter: .comma, selection: range, cancelled: { false }) else {
                throw Failure(stage: "delimited-column-unsafe-edit-admitted")
            }
        }
        let large = String(repeating: "x", count: 66 * 1024) + ",y"
        guard case .unavailable? = EditorDelimitedPreview.editColumn(.duplicate, in: large, delimiter: .comma,
            selection: r(0), cancelled: { false }) else { throw Failure(stage: "delimited-column-output-budget-ignored") }
        try need(EditorDelimitedPreview.editColumn(.duplicate, in: csv, delimiter: .comma, selection: selection,
            cancelled: { true }) == nil, "delimited-column-edit-cancelled")
    }

    private static func verifyDelimitedHeadingModel() throws {
        let csv = "😀,State\r\none,\"a line\r\nwith \"\"quotes\"\"\"\nlast,"
        guard case .available(let column)? = EditorDelimitedPreview.prepareColumnHeading(csv, delimiter: .comma,
            selection: (csv as NSString).range(of: "quotes"), cancelled: { false }),
              case .replacement(let edit)? = column.renameHeading(to: "Status, \"full\"", cancelled: { false }) else {
            throw Failure(stage: "delimited-heading-csv-refused")
        }
        let updated = (csv as NSString).replacingCharacters(in: edit.range, with: edit.text)
        try need(column.heading == "State" && column.address.name == "B2" && edit.range == r(3, 5)
            && edit.text == "\"Status, \"\"full\"\"\""
            && updated == "😀,\"Status, \"\"full\"\"\"\r\none,\"a line\r\nwith \"\"quotes\"\"\"\nlast,",
            "delimited-heading-renames-one-raw-field-with-escaped-quotes")
        try need((updated as NSString).substring(with: edit.selection) == edit.text,
            "delimited-heading-selection-tracks-the-new-header")

        let tsv = "é\t\"literal\"\r\nnext\trow"
        guard case .available(let first)? = EditorDelimitedPreview.prepareColumnHeading(tsv, delimiter: .tab,
            selection: r(0), cancelled: { false }),
              case .replacement(let tsvEdit)? = first.renameHeading(to: "e\u{301}", cancelled: { false }) else {
            throw Failure(stage: "delimited-heading-preserves-unicode-spelling")
        }
        try need(tsvEdit.text.utf8.elementsEqual("e\u{301}".utf8) && tsvEdit.range == r(0, 1),
            "delimited-heading-does-not-normalize-the-proposed-spelling")
        for name in ["", " \t", "line\nbreak", "inside\tcolumn", String(repeating: "x", count: 2_049)] {
            guard case .unavailable? = first.renameHeading(to: name, cancelled: { false }) else {
                throw Failure(stage: "delimited-heading-invalid-name-admitted")
            }
        }
        guard case .unchanged? = first.renameHeading(to: "é", cancelled: { false }) else {
            throw Failure(stage: "delimited-heading-unchanged-generated-edit")
        }
        try need(first.renameHeading(to: "New", cancelled: { true }) == nil, "delimited-heading-edit-cancelled")
    }

    private static func verifyDelimitedRowEditModel() throws {
        func edit(_ command: EditorDelimitedPreview.RowCommand, _ draft: String, at selection: NSRange,
                  delimiter: EditorDelimitedPreview.Delimiter = .comma) throws -> (String, NSRange) {
            guard case .replacement(let replacement)? = EditorDelimitedPreview.editRow(command, in: draft,
                delimiter: delimiter, selection: selection, cancelled: { false }) else {
                throw Failure(stage: "delimited-row-edit-refused")
            }
            try need(replacement.range.length == 0, "delimited-row-edit-keeps-original-bytes")
            let updated = (draft as NSString).replacingCharacters(in: replacement.range, with: replacement.text)
            return (updated, replacement.selection)
        }
        let header = "Name,Note\r\n", row = "🧭,\"line 1\r\nline 2\"", tail = "Other,tail"
        let csv = header + row + "\r\n" + tail
        let selection = (csv as NSString).range(of: "line 2")
        let (duplicated, movedSelection) = try edit(.duplicate, csv, at: selection)
        try need(duplicated == header + row + "\r\n" + row + "\r\n" + tail
            && movedSelection.location == selection.location + row.utf16.count + 2
            && (duplicated as NSString).substring(with: movedSelection) == "line 2", "delimited-row-duplicates-multiline-record")
        let (above, first) = try edit(.insertAbove, csv, at: selection)
        let (below, second) = try edit(.insertBelow, csv, at: selection)
        try need(above == header + ",\r\n" + row + "\r\n" + tail && first == r(header.utf16.count), "delimited-row-blank-above")
        try need(below == header + row + "\r\n,\r\n" + tail && second == r(header.utf16.count + row.utf16.count + 2),
            "delimited-row-blank-below")

        let tsv = "Name\tColour\rA\t  literal \""
        let (withTail, _) = try edit(.insertBelow, tsv, at: r(tsv.utf16.count), delimiter: .tab)
        try need(withTail == tsv + "\r\t", "delimited-row-keeps-tsv-and-final-ending")
        let (single, _) = try edit(.insertBelow, "Header", at: r(3), delimiter: .tab)
        try need(single == "Header\n\n", "delimited-row-materializes-empty-one-column-tail")

        for (draft, caret) in [("a,b\nonly", 0), ("a,b\n\"open", 0), ("a\rb\n", 2)] {
            guard case .unavailable? = EditorDelimitedPreview.editRow(.insertAbove, in: draft,
                delimiter: .comma, selection: r(caret), cancelled: { false }) else {
                throw Failure(stage: "delimited-row-unsafe-edit-admitted")
            }
        }
        try need(EditorDelimitedPreview.editRow(.duplicate, in: csv, delimiter: .comma, selection: selection,
            cancelled: { true }) == nil, "delimited-row-cancelled")

        let compass = (csv as NSString).range(of: "🧭")
        guard case .replacement(let moved)? = EditorDelimitedPreview.editRow(.moveDown, in: csv, delimiter: .comma,
            selection: compass, cancelled: { false }) else { throw Failure(stage: "delimited-row-move-refused") }
        let movedText = (csv as NSString).replacingCharacters(in: moved.range, with: moved.text)
        try need(movedText == header + tail + "\r\n" + row && moved.range.location == header.utf16.count
            && (movedText as NSString).substring(with: moved.selection) == "🧭", "delimited-row-move-keeps-source-and-selection")
        guard case .replacement(let restored)? = EditorDelimitedPreview.editRow(.moveUp, in: movedText, delimiter: .comma,
            selection: moved.selection, cancelled: { false }) else { throw Failure(stage: "delimited-row-move-back-refused") }
        try need((movedText as NSString).replacingCharacters(in: restored.range, with: restored.text) == csv
            && restored.selection == compass, "delimited-row-move-up-restores-exact-text")
        guard case .unavailable? = EditorDelimitedPreview.editRow(.moveUp, in: csv, delimiter: .comma,
            selection: r(0), cancelled: { false }),
              case .unavailable? = EditorDelimitedPreview.editRow(.moveDown, in: "\nlast", delimiter: .tab,
                selection: r(0), cancelled: { false }) else { throw Failure(stage: "delimited-row-move-refuses-boundary-or-lost-row") }
        guard case .unchanged? = EditorDelimitedPreview.editRow(.moveDown, in: "same\nsame", delimiter: .tab,
            selection: r(0), cancelled: { false }) else { throw Failure(stage: "delimited-row-move-unchanged") }

        func deleting(_ text: String, at caret: NSRange, delimiter: EditorDelimitedPreview.Delimiter = .comma)
            throws -> (String, NSRange) {
            guard case .replacement(let edit)? = EditorDelimitedPreview.editRow(.remove, in: text, delimiter: delimiter,
                selection: caret, cancelled: { false }) else { throw Failure(stage: "delimited-row-delete-refused") }
            return ((text as NSString).replacingCharacters(in: edit.range, with: edit.text), edit.selection)
        }
        try need(try deleting(csv, at: compass) == (header + tail, r(header.utf16.count)),
            "delimited-row-delete-removes-the-entire-quoted-record")
        try need(try deleting("first,one\r\nlast,two", at: r(14)) == ("first,one", r(0)),
            "delimited-row-delete-preserves-the-unterminated-final-record")
        try need(try deleting("first\r\n\nlast", at: r(9), delimiter: .tab) == ("first\r\n\n", r(7)),
            "delimited-row-delete-keeps-an-explicit-empty-record")
        try need(try deleting("only\n", at: r(0), delimiter: .tab) == ("", r(0)),
            "delimited-row-delete-can-empty-the-draft")
        guard case .unavailable? = EditorDelimitedPreview.editRow(.remove, in: "a\rb\n\nz", delimiter: .tab,
            selection: r(2), cancelled: { false }) else { throw Failure(stage: "delimited-row-delete-refuses-line-merge") }
    }

    private static func verifyDelimitedCellMatchesModel() throws {
        let csv = "name,note\r\n😀,value\r\nfirst,\"value\"\r\nvalue,VALUE\r\nsecond, value\r\nlast,value"
        let selected = (csv as NSString).range(of: "value")
        guard case .matches(let matches, false)? = EditorDelimitedPreview.matchingCells(
            containing: selected, in: csv, delimiter: .comma, cancelled: { false }) else {
            throw Failure(stage: "CSV matching cells did not recognize the selected field")
        }
        try need(matches.map(\.address.name) == ["B2", "B3", "B6"] && matches.map(\.isSelected) == [true, false, false]
            && matches.map { (csv as NSString).substring(with: $0.range) } == ["value", "\"value\"", "value"],
            "CSV matching cells use exact parsed column values and original UTF-16 source ranges")
        let tsv = "field\tcafé\nrow\tcafe\u{301}\nlast\tcafé"
        guard case .matches(let unicode, false)? = EditorDelimitedPreview.matchingCells(
            containing: r(6), in: tsv, delimiter: .tab, cancelled: { false }) else {
            throw Failure(stage: "TSV matching cells could not prepare Unicode input")
        }
        try need(unicode.map(\.address.name) == ["B1", "B3"], "TSV preserves exact spelling when comparing cells")
        let large = String(repeating: "x,\n", count: 129)
        guard case .matches(let capped, true)? = EditorDelimitedPreview.matchingCells(
            containing: r(2), in: large, delimiter: .comma, cancelled: { false }) else {
            throw Failure(stage: "Matching cells should report its bounded result list")
        }
        try need(capped.count == 128 && capped.last?.address.name == "B128" && capped.allSatisfy { $0.range.length == 0 },
            "Matching cells include empty fields and cap the review at 128")
        guard case .unavailable? = EditorDelimitedPreview.matchingCells(
            containing: r(0, 4), in: "a,b\nc,d", delimiter: .comma, cancelled: { false }),
              case .unavailable? = EditorDelimitedPreview.matchingCells(
                containing: r(0), in: "a,b\n\"unclosed", delimiter: .comma, cancelled: { false }) else {
            throw Failure(stage: "Matching cells must refuse spanning selections and malformed CSV")
        }
        try need(EditorDelimitedPreview.matchingCells(containing: r(0), in: "cell", delimiter: .tab,
            cancelled: { true }) == nil, "Matching cells retire a cancelled read")
    }

    private static func verifyMarkdownHeadingLinkModel() throws {
        let draft = """
        # Intro
        ## Intro-1
        ## Intro
        ## Useful _notes_ Θ!

        Underlined heading
        ------------------

        [Repeat here](#intro-2)
        [Encoded heading](#useful-notes-%CE%B8)
        [Reference jump][section]
        [Missing](#not-present)
        [Other file](./page.md#intro)
        [Web page](https://example.invalid/#intro)
        ![Image caption](#intro)
        `[Code only](#intro)`

        [section]: #underlined-heading
        """
        let source = draft as NSString
        func plan(on text: String, length: Int = 0) -> EditorLineCommandPlan {
            let caret = source.range(of: text).location + 1
            return EditorLineCommands.plan(.followMarkdownHeading, text: draft,
                selection: .init(location: caret, length: length), maximumBytes: 128 << 10)
        }
        for (link, header) in [("Repeat here", "## Intro\n"), ("Encoded heading", "## Useful"),
                               ("Reference jump", "Underlined heading\n")] {
            try need(plan(on: link) == .select(.init(location: source.range(of: header).location, length: 0)),
                "Markdown heading jump must use the exact rendered or numbered heading")
        }
        try need(plan(on: "Missing") == .refused(.markdownHeadingLink(.noHeading)), "A missing heading leaves the selection in place")
        for link in ["Other file", "Web page", "Image caption", "Code only"] {
            try need(plan(on: link) == .refused(.markdownHeadingLink(.noLink)), "Only links to this draft can produce a heading selection")
        }
        try need(plan(on: "Repeat here", length: 2) == .refused(.markdownHeadingLink(.noLink)),
            "A range selection cannot supply a verified link caret")
        let large = String(repeating: "x", count: (128 << 10) + 1)
        try need(EditorLineCommands.plan(.followMarkdownHeading, text: large, selection: .init(location: 0, length: 0),
            maximumBytes: 256 << 10) == .refused(.markdownHeadingLink(.partialDraft)), "The heading resolver must keep its draft limit")
    }

    private static func verifyHTMLFragmentModel() throws {
        let draft = """
        <!-- <base href="https://example.invalid/"> <p id=Intro> -->
        <script>const example = '<p id=Intro>';</script>
        <textarea><p id=Intro>Text</p></textarea>
        <template><p id=Intro>Template</p><a href='#Intro'>Template link</a></template>
        <noscript><p id=Intro>Noscript</p></noscript>
        <p id=intro>Different case</p>
        <a name="Intro">Legacy when there is no ID</a>
        <a HREF = '#Intro'>Go</a>
        <h1 ID="Intro" data-demo='id="Intro"'>Title</h1>
        <a href=#Intro>Again</a>
        <area href="#Caf%C3%A9">
        <p id="Café">Unicode</p>
        <a href="#two%2Dwords">Encoded spelling</a>
        <p id=two-words>Decoded spelling</p>
        <p id=two%2Dwords>Literal spelling wins</p>
        <a href="#legacy">Old link</a><a name=legacy>Old target</a>
        <a href="other.html#Intro">Other file</a>
        <a href="#Intro&amp;">Entity</a>
        <a href="#Intro:~:text=Title">Text fragment</a>
        <a href="#absent">Missing</a>
        """
        let source = draft as NSString
        func at(_ sample: String, in text: String? = nil) -> Int {
            ((text ?? draft) as NSString).range(of: sample, options: [.literal, .backwards]).location + 1
        }
        func matches(_ sample: String, toward direction: EditorDraftReferenceDirection = .target, in text: String? = nil,
                     expecting locations: [Int]) throws {
            let result = EditorHTMLFragments.find(in: text ?? draft, at: at(sample, in: text), toward: direction, cancelled: { false })
            guard case .matches(_, let rows, let more) = result else { throw Failure(stage: "html-fragment-no-match") }
            try need(rows.map(\.offset) == locations && !more, "HTML fragment lookup must keep exact source positions and order")
        }
        let title = source.range(of: "Intro\" data-demo", options: .literal).location
        let go = source.range(of: "#Intro'>Go", options: .literal).location
        let again = source.range(of: "#Intro>Again", options: .literal).location
        try matches("#Intro'>Go", expecting: [title])
        try matches("Intro\" data-demo", toward: .references, expecting: [go, again])
        try matches("#Caf%C3%A9", expecting: [at("Café") - 1])
        try matches("#two%2Dwords", expecting: [at("two%2Dwords>") - 1])
        try matches("#legacy", expecting: [at("legacy>Old target") - 1])
        let duplicate = draft + "\n<h2 id=Intro>Duplicate</h2>"
        try matches("#Intro'>Go", in: duplicate, expecting: [title, at("Intro>Duplicate", in: duplicate) - 1])
        let base = draft + "\n<base href=\"https://example.invalid/\">"
        for (sample, text) in [("other.html#Intro", draft), ("#Intro&amp;", draft), ("#Intro:~:", draft),
                               ("#absent", draft), ("#Intro'>Go", base), ("Intro>Template", draft)] {
            let result = EditorHTMLFragments.find(in: text, at: at(sample, in: text), toward: .target, cancelled: { false })
            guard case .unavailable = result else { throw Failure(stage: "html-fragment-unqualified-source") }
        }
        let large = draft + String(repeating: "x", count: 128 << 10)
        guard case .unavailable = EditorHTMLFragments.find(in: large, at: go, toward: .target, cancelled: { false }) else {
            throw Failure(stage: "html-fragment-draft-limit")
        }
    }

    private static func verifyXMLElementXPathModel() throws {
        let draft = """
        <!-- Outside the root -->
        <root xmlns="urn:generated" xmlns:n="urn:first" xmlns:m="urn:second">
          <n:item id="first" />
          <!-- <item /> -->
          <![CDATA[<item />]]>
          <m:item id="second"><leaf id="selected"/></m:item>
          <item id="third"/>
          <é id="composed"/><e\u{301} id="decomposed"/>
        </root>
        """
        let source = draft as NSString
        let tree = try XMLDocument(xmlString: draft, options: [.nodeLoadExternalEntitiesNever])
        func path(at sample: String, identifies id: String) throws -> String {
            let position = source.range(of: sample, options: .literal).location
            guard case .found(let path) = try EditorMarkupSyntax.elementXPath(in: draft, selection: r(position)) else {
                throw Failure(stage: "xml-xpath-no-element")
            }
            let nodes = try tree.nodes(forXPath: path)
            try need(nodes.count == 1 && (nodes.first as? XMLElement)?.attribute(forName: "id")?.stringValue == id,
                "xml-xpath-evaluates-to-exact-element-\(id)")
            return path
        }
        let second = try path(at: "id=\"second\"", identifies: "second")
        try need(second == "/*[1][local-name()='root']/*[2][local-name()='item']", "xml-xpath-counts-element-siblings")
        try need(try EditorMarkupSyntax.location(ofElementXPath: second + "\n", in: draft) == .found(source.range(of: "<m:item").location),
            "xml-xpath-lookup-checks-the-exact-namespaced-sibling")
        let leaf = try path(at: "id=\"selected\"", identifies: "selected")
        try need(leaf == second + "/*[1][local-name()='leaf']", "xml-xpath-contains-ancestors")
        try need(try EditorMarkupSyntax.location(ofElementXPath: leaf, in: draft) == .found(source.range(of: "<leaf").location)
            && EditorMarkupSyntax.location(ofElementXPath: second + "/*[1][local-name()='other']", in: draft) == .noElement
            && EditorMarkupSyntax.location(ofElementXPath: "//*[local-name()='leaf']", in: draft) == .noElement,
            "xml-xpath-lookup-admits-only-current-copied-element-paths")
        _ = try path(at: "id=\"first\"", identifies: "first")
        _ = try path(at: "id=\"third\"", identifies: "third")
        _ = try path(at: "id=\"composed\"", identifies: "composed")
        let decomposed = try path(at: "id=\"decomposed\"", identifies: "decomposed")
        try need(try EditorMarkupSyntax.location(ofElementXPath: decomposed, in: draft)
            == .found(source.range(of: "<e\u{301}", options: .literal).location)
            && EditorMarkupSyntax.location(ofElementXPath: decomposed.precomposedStringWithCanonicalMapping, in: draft) == .noElement,
            "xml-xpath-lookup-requires-exact-source-name-spelling")

        let span = source.range(of: "<n:item id=\"first\" />\n  <!--")
        try need(try EditorMarkupSyntax.elementXPath(in: draft, selection: span) == .found("/*[1][local-name()='root']"),
            "xml-xpath-spanning-selection-uses-containing-element")
        try need(try EditorMarkupSyntax.elementXPath(in: draft, selection: r(0)) == .noElement, "xml-xpath-outside-root")
        for unsupported in ["<root><node></root>", "<p:root/>", "<!DOCTYPE root><root/>"] {
            guard case .unavailable = try EditorMarkupSyntax.elementXPath(in: unsupported, selection: r(0)) else {
                throw Failure(stage: "xml-xpath-rejects-invalid-or-opaque-draft")
            }
            guard case .unavailable = try EditorMarkupSyntax.location(ofElementXPath: "/*[1][local-name()='root']", in: unsupported) else {
                throw Failure(stage: "xml-xpath-lookup-refuses-invalid-or-opaque-draft")
            }
        }
        let plist = #"<plist version="1.0"><dict><key>Enabled</key><true/></dict></plist>"#
        let plistPath = "/*[1][local-name()='plist']/*[1][local-name()='dict']/*[2][local-name()='true']"
        try need(try EditorMarkupSyntax.elementXPath(in: plist, selection: r((plist as NSString).range(of: "<true/>").location),
                                                   propertyList: true) == .found(plistPath)
            && EditorMarkupSyntax.location(ofElementXPath: plistPath, in: plist, propertyList: true)
                == .found((plist as NSString).range(of: "<true/>").location), "xml-xpath-property-list-source")
        let declaration = #"<?xml version="1.0" encoding="UTF-16"?>"# + "\n"
        let utf16XML = declaration + draft
        let utf16Plist = declaration + plist
        for encoding: TextDocumentFormat.Encoding in [.utf16LittleEndian, .utf16BigEndian] {
            let offset = (utf16XML as NSString).range(of: "<leaf").location
            try need(try EditorMarkupSyntax.elementXPath(in: utf16XML, selection: r(offset), encoding: encoding) == .found(leaf)
                && EditorMarkupSyntax.location(ofElementXPath: leaf, in: utf16XML, encoding: encoding) == .found(offset),
                "xml-xpath-preserves-UTF16-editor-offsets")
            guard case .document(let rows)? = EditorDocumentPreview.prepare(utf16Plist, format: .propertyList, encoding: encoding,
                cancelled: { false }), rows.contains(where: { $0.propertyListBoolean?.isTrue == true }) else {
                throw Failure(stage: "UTF-16-checked-property-list-structure")
            }
        }
        guard case .unavailable = try EditorXMLCheck.check(utf16XML),
              case .unavailable = try EditorXMLCheck.check(declaration.replacingOccurrences(of: "UTF-16", with: "UTF-8") + draft,
                encoding: .utf16LittleEndian) else { throw Failure(stage: "XML-declaration-checked-against-draft-encoding") }
    }

    private static func verifyXMLProjectOutlineModel() throws {
        func outline(_ draft: String) -> EditorDocumentOutline {
            EditorDocumentOutline.prepare(text: draft, syntax: TextSyntax.color(draft, language: .xml),
                language: .xml, lines: .init(draft), cancelled: { false })
        }
        let solution = """
            <Solution>
              <Folder Name="/Core/">
                <Project Path='src/Core.csproj' />
                <File Path="README.md" />
              </Folder>
              <Project Path="Other.fsproj" />
            </Solution>
            """
        let list = outline(solution)
        let source = solution as NSString
        try need(list.availability == .ready && list.entries.map(\.displayTitle)
            == ["Solution", "Folder · /Core/", "Project · src/Core.csproj", "File · README.md", "Project · Other.fsproj"]
            && list.entries.map(\.depth) == [0, 1, 2, 2, 1]
            && list.entries.filter { $0.title == "Project" }.allSatisfy { source.character(at: $0.offset) == 60 },
            "Name XML solution folders and project paths at their draft declarations")
        let project = """
            <Project Sdk="Microsoft.NET.Sdk">
              <Import Project="$(MSBuildProjectDirectory)/Generated.props" />
              <ItemGroup>
                <PackageReference Include="Example.Core" Version="1.2.3" />
                <PackageVersion Update="Other" Version="4.5.6" />
                <ProjectReference Include="../Shared/Shared.csproj" />
              </ItemGroup>
              <Target Name="PrepareAssets">
                <Message Text="A generated example" />
              </Target>
            </Project>
            """
        let titles = outline(project).entries.map(\.displayTitle)
        try need(titles == ["Project", "Import · $(MSBuildProjectDirectory)/Generated.props", "ItemGroup",
            "PackageReference · Example.Core", "PackageVersion · Other", "ProjectReference · ../Shared/Shared.csproj",
            "Target · PrepareAssets", "Message"],
            "Display MSBuild attributes as source even when they look like evaluated expressions")
        let ambiguous = #"<Solution><Project Path="first" Path="second"/><Project Path="bad"Name="joined"/></Solution>"#
        let generic = #"<Catalog><Project Path="whatever"/></Catalog>"#
        try need(outline(ambiguous).entries.allSatisfy { $0.headingDetail == nil }
            && outline(generic).entries.allSatisfy { $0.headingDetail == nil },
            "Do not label malformed attributes or generic XML as a solution")
        let invalid = "<Solution><Folder Name=\"/Core/\">\n<Path>raw</Path>"
        try need(outline(invalid).diagnostic?.message.contains("</Folder>") == true,
            "Keep the XML closing-tag diagnostic based on the tag name")
    }

    private static func verifyXMLElementReferencesModel() throws {
        let draft = #"""
        <svg xmlns="http://www.w3.org/2000/svg">
          <defs><linearGradient id="paint"/><clipPath xml:id = 'outline'/></defs>
          <!-- <rect fill="url(#paint)" /> -->
          <![CDATA[<use href="#paint"/>]]>
          <rect fill="url(#paint)" clip-path="url(#outline)"/>
          <use href="#paint"/><use href="https://example.test/art.svg#paint"/>
          <path id="é"/><path id="é"/>
        </svg>
        """#
        let source = draft as NSString
        func value(after delimiter: String, in text: NSString? = nil) -> Int {
            NSMaxRange((text ?? source).range(of: delimiter, options: .literal))
        }
        func offsets(_ query: EditorXMLReferences.Query, in text: String? = nil,
                     encoding: TextDocumentFormat.Encoding = .utf8) throws -> [Int] {
            guard case .matches(_, let rows, false) = try EditorXMLReferences.find(query, in: text ?? draft, encoding: encoding)
            else { throw Failure(stage: "xml-id-reference-missing") }
            return rows.map(\.offset)
        }
        let declaration = value(after: "id=\"")
        let fill = value(after: "  <rect fill=\"")
        let use = value(after: "  <use href=\"")
        let clip = value(after: "xml:id = '")
        try need(try offsets(.atCaret(fill + 5, .target)) == [declaration]
            && offsets(.atCaret(use + 1, .target)) == [declaration]
            && offsets(.id("#outline")) == [clip], "xml-id-follows-literal-attributes")
        try need(try offsets(.atCaret(declaration, .references)) == [fill, use],
            "xml-refs-skip-comment-cdata-and-external-url")
        try need(try offsets(.id("é")) == [value(after: "<path id=\"é") - 1]
            && offsets(.id("é")) == [value(after: "<path id=\"é") - 2],
            "xml-id-preserves-exact-utf16-spelling")
        let native = #"<?xml version="1.0" encoding="UTF-16"?>"# + "\n" + draft
        let nativeSource = native as NSString
        for encoding: TextDocumentFormat.Encoding in [.utf16LittleEndian, .utf16BigEndian] {
            try need(try offsets(.id("paint"), in: native, encoding: encoding) == [value(after: "id=\"", in: nativeSource)],
                "xml-id-uses-the-captured-draft-encoding")
        }
        let ambiguous = draft.replacingOccurrences(of: "</svg>", with: "<path id=\"paint\"/></svg>")
        let entity = draft.replacingOccurrences(of: "</svg>", with: "<path id=\"&#112;aint\"/></svg>")
        let customBase = draft.replacingOccurrences(of: "<svg ", with: "<svg xml:base=\"https://example.test/\" ")
        for text in [ambiguous, entity, "<!DOCTYPE root><root id=\"paint\"/>", "<root id=\"paint\"><item></root>"] {
            guard case .unavailable = try EditorXMLReferences.find(.id("paint"), in: text, encoding: .utf8)
            else { throw Failure(stage: "xml-id-refuses-ambiguous-or-unsafe-draft") }
        }
        let baseCaret = value(after: "  <use href=\"", in: customBase as NSString)
        guard case .unavailable = try EditorXMLReferences.find(.atCaret(baseCaret, .target), in: customBase, encoding: .utf8),
              EditorXMLReferences.requestedID("https://example.test/#paint") == nil
        else { throw Failure(stage: "xml-id-refuses-external-references") }
    }

    private static func verifyCSSCustomPropertyModel() throws {
        let draft = #"""
        :root { --Accent: green; --accent: blue; --co\6cor: red; }
        .panel {
          color: var(--Accent, var(--accent));
          border-color: VAR(/* gap */ --color);
          outline-color: var(--c\6f lor);
          content: "var(--Accent)";
          background: url(var(--Accent));
          --raw: var(, --Accent);
          --invalid: var(--Accent + white);
          --space: var (--Accent);
        }
        /* .other { --Accent: pink; color: var(--Accent); } */
        @media (prefers-color-scheme: dark) { .panel { --Accent: white; } }
        """#
        let source = draft as NSString
        func at(_ sample: String, after prefix: String = "") -> Int {
            source.range(of: prefix + sample, options: .literal).location + prefix.utf16.count
        }
        func check(_ offset: Int, _ direction: EditorDraftReferenceDirection,
                   named name: String, expecting locations: [Int]) throws {
            let result = EditorCSSCustomProperties.find(in: draft, language: .css, at: offset + 1,
                                                        toward: direction, cancelled: { false })
            guard case .matches(let identifier, let rows, let hasMore) = result else {
                throw Failure(stage: "css-property-no-match")
            }
            try need(identifier == name && rows.map(\.offset) == locations && !hasMore, "css-property-exact-name-and-location")
        }
        let upper = at("--Accent: green"), lower = at("--accent: blue")
        let escaped = at(#"--co\6cor:"#)
        let upperUse = at("--Accent,", after: "color: var(")
        let lowerUse = at("--accent)", after: "var(")
        let colorUse = at("--color);", after: "/* gap */ ")
        let escapedUse = at(#"--c\6f lor);"#, after: "outline-color: var(")
        try check(upperUse, .target, named: "--Accent", expecting: [upper, at("--Accent: white")])
        try check(lowerUse, .target, named: "--accent", expecting: [lower])
        try check(upper, .references, named: "--Accent", expecting: [upperUse])
        try check(colorUse, .target, named: "--color", expecting: [escaped])
        try check(escaped, .references, named: "--color", expecting: [colorUse, escapedUse])
        for location in [at("--Accent", after: "content: \"var("), at("--Accent", after: "url(var("),
                         at("--Accent", after: "var(, "), at("--Accent + white"), at("--Accent", after: "var (")] {
            let result = EditorCSSCustomProperties.find(in: draft, language: .css, at: location + 1,
                                                        toward: .target, cancelled: { false })
            guard case .unavailable = result else { throw Failure(stage: "css-property-unqualified-reference") }
        }
    }

    private static func verifyCodeNameSearchModel() throws {
        func query(_ text: String, word: String, language: TextSyntaxLanguage = .swift) throws -> EditorCodeNameSearch {
            let source = text as NSString
            let first = source.range(of: word, options: .literal)
            guard first.location != NSNotFound, case .tokens(let tokens) = TextSyntax.color(text, language: language),
                  let origin = EditorCodeNameSearch.identifier(in: source, at: r(first.location + 1), language: language),
                  origin == first else { throw Failure(stage: "Find code name anchor") }
            return .init(language: language, origin: origin, tokens: tokens, lines: .init(text))
        }
        let text = """
        let count = 7
        let next = count + countdown + other_count
        // count stays hidden
        let label = "count"
        let different = Count
        print(count)
        """
        let search = try query(text, word: "count")
        let result = search.find(in: text, cancelled: { false })
        try need(result?.name == "count" && result?.matches.map(\.line) == [1, 2, 6]
            && result?.matches.last?.column == 7 && result?.matches.last?.excerpt == "print(count)"
            && result?.isPartial == false && search.find(in: text, cancelled: { true }) == nil,
            "Find exact code names with source context, skipping comments, strings and partial names")
        let source = text as NSString
        let partial = NSRange(location: search.origin.location + 1, length: search.origin.length - 1)
        let comment = source.range(of: "count stays")
        let ignored = EditorCodeNameSearch(language: .swift, origin: r(comment.location, 5), tokens: search.tokens, lines: search.lines)
        try need(EditorCodeNameSearch.identifier(in: source, at: partial, language: .swift) == nil
            && ignored.find(in: text, cancelled: { false }) == nil, "Refuse partial names and names inside ignored text")

        let script = "const $café = 1; $café + $café2; '$café'"
        let scriptQuery = try query(script, word: "$café", language: .javascript)
        try need(scriptQuery.find(in: script, cancelled: { false })?.matches.count == 2,
            "Find exact Unicode names with a JavaScript prefix")
        let extended = "let 𐐀name = 1\nprint(𐐀name)\n"
        let extendedSource = extended as NSString
        let expected = extendedSource.range(of: "𐐀name")
        try need(EditorCodeNameSearch.identifier(in: extendedSource, at: r(NSMaxRange(expected)), language: .swift) == expected,
            "Keep Unicode scalar boundaries when the caret follows a name")
        let many = String(repeating: "value\n", count: EditorCodeNameSearch.maximumMatches + 1)
        let bounded = try query(many, word: "value").find(in: many, cancelled: { false })
        try need(bounded?.isPartial == true && bounded?.matches.count == EditorCodeNameSearch.maximumMatches,
            "Report the bounded result limit")

        let kotlin = #"""
        val amount = 0
        class Meter {
            fun read(amount: Int): Int {
                val adjusted = amount + 1
                fun nested(amount: Int): Int { return amount }
                println("amount ${amount}", amount) // amount
                return adjusted
            }
            fun sibling(amount: Int): Int { return amount }
        }
        """#
        func kotlinScope(_ text: String) throws -> EditorCodeNameSearch.ScopeSelection? {
            let source = text as NSString
            let origin = source.range(of: "amount + 1").location
            let syntax = TextSyntax.color(text, language: .kotlin)
            guard origin != NSNotFound, case .tokens(let tokens) = syntax,
                  let name = EditorCodeNameSearch.identifier(in: source, at: r(origin + 1), language: .kotlin)
            else { throw Failure(stage: "Kotlin identifier") }
            let lines = EditorLineIndex(text)
            let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .kotlin,
                lines: lines, preparedDelimiters: EditorDelimiterWalk.capture(in: text, syntax: syntax, language: .kotlin,
                    cancelled: { false }), cancelled: { false })
            guard let scope = outline.scope(containing: name), scope.entry.title == "read" else {
                throw Failure(stage: "Recognize Kotlin function body")
            }
            let query = EditorCodeNameSearch(language: .kotlin, origin: name, tokens: tokens, lines: lines)
            return query.scoped(to: scope, in: outline, source: source)
        }
        guard let scoped = try kotlinScope(kotlin) else { throw Failure(stage: "Kotlin name scope") }
        let matches = scoped.query.find(in: kotlin, within: scoped.range, excluding: scoped.descendants, cancelled: { false })
        try need(matches?.matches.map(\.line) == [3, 4, 6],
            "Select the Kotlin signature and body while ignoring sibling and nested declarations, comments and templates")
        let changed = kotlin.replacingOccurrences(of: "fun nested(amount: Int): Int { return amount }",
            with: "fun nested(amount: Int): Int = amount")
        try need(try kotlinScope(changed) == nil, "A nested definition without a checked body withholds Kotlin selection")
    }
    private static func grammarIssue(_ plan: EditorLineCommandPlan) -> EditorDiagnostic? {
        guard case .refused(.jsonSyntaxIssue(let issue)) = plan else { return nil }
        return issue
    }
    private static func wait(_ stage: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !ready() {
            try need(.now < deadline, stage)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private final class Probe: @unchecked Sendable {
        struct Counts: Sendable {
            var preparations = 0, preparationsFinished = 0, deliveries = 0, deliveriesFinished = 0
            var activePreparations = 0, activeDeliveries = 0, peakPreparations = 0
            var mainPreparation = false, offMainDelivery = false
            var drained: Bool { activePreparations == 0 && activeDeliveries == 0
                && preparations == preparationsFinished && deliveries == deliveriesFinished }
        }
        private let lock = NSLock()
        private var counts = Counts()
        func record(_ event: EditorLineCommandController.VerificationEvent) {
            lock.lock(); defer { lock.unlock() }
            switch event {
            case .preparationStarted:
                counts.preparations += 1; counts.activePreparations += 1
                counts.peakPreparations = max(counts.peakPreparations, counts.activePreparations)
                counts.mainPreparation = counts.mainPreparation || Thread.isMainThread
            case .preparationFinished: counts.preparationsFinished += 1; counts.activePreparations -= 1
            case .deliveryStarted:
                counts.deliveries += 1; counts.activeDeliveries += 1
                counts.offMainDelivery = counts.offMainDelivery || !Thread.isMainThread
            case .deliveryFinished: counts.deliveriesFinished += 1; counts.activeDeliveries -= 1
            }
        }
        var snapshot: Counts { lock.lock(); defer { lock.unlock() }; return counts }
    }
    private actor PreparationHold {
        private var used = false, released = false
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var entered = false
        func pauseOnce() async {
            guard !used else { return }; used = true; entered = true
            guard !released else { return }
            await withCheckedContinuation { continuation = $0 }
        }
        func release() { released = true; continuation?.resume(); continuation = nil }
    }

    /// Uses a private application-defined event and one LOCAL monitor; no new
    /// NSApplication subclass, global monitor, CGEvent or real keyboard gesture.
    @MainActor private final class Events {
        private struct Job {
            let body: @MainActor () throws -> Void
            let continuation: CheckedContinuation<Void, Error>
            let watchdog: Task<Void, Never>
        }
        private var monitor: Any?
        private var next = 0
        private var jobs: [Int: Job] = [:]
        private(set) var unexpectedInputCount = 0
        init() throws {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.applicationDefined, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
                let consumed = MainActor.assumeIsolated { self?.receive(event) ?? false }
                return consumed ? nil : event
            }
            try need(monitor != nil, "local-event-monitor")
        }
        private func receive(_ event: NSEvent) -> Bool {
            if event.type != .applicationDefined {
                // Count only; never record characters, buttons or other apps.
                unexpectedInputCount += 1
                return false
            }
            guard event.type == .applicationDefined, event.data2 == 0x4C494E45,
                  let job = jobs.removeValue(forKey: event.data1) else { return false }
            job.watchdog.cancel()
            do { try job.body(); job.continuation.resume() }
            catch { job.continuation.resume(throwing: error) }
            return true
        }
        func perform(_ body: @escaping @MainActor () throws -> Void = {}) async throws {
            try need(jobs.isEmpty && next < 4096, "bounded-native-event-queue")
            next += 1; let token = next
            guard let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                context: nil, subtype: 0, data1: token, data2: 0x4C494E45) else {
                throw Failure(stage: "native-event-construction")
            }
            try await withCheckedThrowingContinuation { continuation in
                let timeout = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    guard let job = self?.jobs.removeValue(forKey: token) else { return }
                    job.continuation.resume(throwing: Failure(stage: "actual-application-event-deadline"))
                }
                jobs[token] = .init(body: body, continuation: continuation, watchdog: timeout)
                NSApp.postEvent(event, atStart: false)
            }
        }
        func close() {
            if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil
            for job in jobs.values { job.watchdog.cancel(); job.continuation.resume(throwing: Failure(stage: "event-owner-closed")) }
            jobs.removeAll()
        }
    }

    @MainActor private final class AdmissionProxy: NSObject, NSTextViewDelegate {
        weak var surface: NativeTextEditorSurface?
        var calls = 0, deny = false
        var admissions: [[String: Int]] = []
        init(_ surface: NativeTextEditorSurface) { self.surface = surface }
        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
            calls += 1
            if admissions.count < 32 {
                admissions.append(["location": affectedCharRange.location, "length": affectedCharRange.length,
                                   "replacementUTF16": replacementString?.utf16.count ?? -1])
            }
            return !deny && surface?.textView(textView, shouldChangeTextIn: affectedCharRange, replacementString: replacementString) == true
        }
        func textDidChange(_ notification: Notification) { surface?.textDidChange(notification) }
        func textViewDidChangeSelection(_ notification: Notification) { surface?.textViewDidChangeSelection(notification) }
    }
    @MainActor private final class Fixture {
        let owner: NativeTextEditorWindow, probe = Probe(), proxy: AdmissionProxy
        var gates: [PreparationHold] = []
        var edits = 0, rejections: [TextDocumentFailure] = [], closeCount = 0, unexpectedSaves = 0
        var items: [Int: NSMenuItem] = [:]
        var facts: [String: Any] = [:]
        var surface: NativeTextEditorSurface { owner.surface }
        var text: EditorCodeTextView { surface.textView }
        var native: NSWindow { owner.window! }
        init(_ title: String, value: TextDocumentValue, selection: NSRange) {
            owner = NativeTextEditorWindow(displayName: "Generated line commands · " + title, installChrome: { _ in })
            proxy = AdmissionProxy(owner.surface)
            owner.shouldClose = { true }
            owner.surface.textView.delegate = proxy
            let observer = probe
            owner.surface.lineCommands.eventForVerification = { observer.record($0) }
            owner.surface.find.motion = { .init(mode: .off) }
            owner.surface.onEdit = { [weak self] _, _ in self?.edits += 1; self?.owner.window?.isDocumentEdited = true }
            owner.surface.onRejectedEdit = { [weak self] value in self?.rejections.append(value) }
            owner.didClose = { [weak self] in self?.closeCount += 1 }
            owner.onSave = { [weak self] in self?.unexpectedSaves += 1 }
            owner.onSaveAs = { [weak self] in self?.unexpectedSaves += 1 }
            owner.onTextCopy = { [weak self] in self?.unexpectedSaves += 1 }
            owner.surface.install(value); owner.surface.textView.setSelectedRange(selection)
            owner.window?.isDocumentEdited = false
            disableFileActions()
        }
        func disableFileActions() {
            for button in [owner.saveButton, owner.saveAsButton, owner.textCopyButton, owner.reloadButton, owner.recoveryButton] {
                button.isEnabled = false
            }
        }
        func presentCurrentLines() throws {
            let shown = try TextDocumentValue.edited(text.string, format: .init(bom: false, lineEnding: .lf))
            try need(surface.present(shown, syntax: .tokens([]), lines: .init(shown.text), for: surface.generation), "present-current-lines")
        }
        func presentCurrentSyntax(_ language: TextSyntaxLanguage) async throws {
            let generation = surface.generation
            let prepared = try await preparedSyntax(language)
            guard surface.present(prepared, for: generation) else { throw Failure(stage: "present-current-syntax") }
        }
        func preparedSyntax(_ language: TextSyntaxLanguage) async throws -> EditorPreparedPresentation {
            let input = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: surface.generation,
                text: text.string, format: surface.documentFormat, language: language,
                options: surface.preparationOptions)
            let result = await Task.detached { EditorPreparationOwner.prepare(input, .init()) }.value
            guard case .presentation(let prepared) = result else { throw Failure(stage: "prepare-current-syntax") }
            return prepared
        }
        func start() async throws {
            owner.showWindow(nil); NSApp.activate(ignoringOtherApps: true)
            try await wait("actual-editor-application-active") { NSApp.isActive }
            native.makeKeyAndOrderFront(nil)
            try await wait("actual-editor-key-window") { self.native.isKeyWindow && self.native.isVisible }
            try need(native.makeFirstResponder(text), "actual-document-first-responder")
            try await wait("actual-menu-owner") { UIVerification.menuItem("Edit", "Lines")?.submenu != nil }
            guard let lines = UIVerification.menuItem("Edit", "Lines")?.submenu else { throw Failure(stage: "editor-lines-menu") }
            for tag in [0, 1, 2, 6, 7, 8] {
                guard let item = lines.items.first(where: { $0.action == NSSelectorFromString("performLineCommand:") && $0.tag == tag }),
                      (item.target as? NativeTextEditorWindow) === owner else { throw Failure(stage: "actual-targeted-line-menu") }
                items[tag] = item
            }
            try need(!owner.saveButton.isEnabled && !owner.saveAsButton.isEnabled && !owner.textCopyButton.isEnabled,
                     "save-capabilities-disabled")
            try need(items.values.allSatisfy { owner.validateUserInterfaceItem($0) }, "actual-menu-validation-enabled")
        }
        func send(_ tag: Int) throws {
            guard let item = items[tag], let action = item.action else { throw Failure(stage: "retained-menu-item") }
            facts["lastRequestedTag"] = tag; facts["lastActualItemTag"] = item.tag
            facts["lastTargetMatchesOwner"] = (item.target as? NativeTextEditorWindow) === owner
            try need(NSApp.sendAction(action, to: item.target, from: item), "actual-menu-target-delivery")
        }
        func surroundItem(_ pair: EditorSurroundingPair) throws -> NSMenuItem {
            guard let item = owner.discoverableCommands().first(where: {
                $0.0.action == NSSelectorFromString("surroundSelection:") && $0.0.tag == pair.rawValue
            })?.0, (item.target as? NativeTextEditorWindow) === owner else {
                throw Failure(stage: "actual-targeted-surround-menu")
            }
            return item
        }
        func hold() -> PreparationHold {
            let gate = PreparationHold(); gates.append(gate)
            surface.lineCommands.preparationHoldForVerification = { await gate.pauseOnce() }
            return gate
        }
        func findFocus() throws {
            surface.find.perform(.showFindInterface)
            try need(native.firstResponder !== text && surface.find.bar.query.currentEditor() != nil, "actual-Find-field-first-responder")
        }
        func diagnostics() -> [String: Any] {
            let p = probe.snapshot, state = surface.lineCommands.stateForVerification
            return ["edits": edits, "rejections": rejections.count, "nativeAdmissionCalls": proxy.calls,
                "applicationActive": NSApp.isActive, "windowKey": native.isKeyWindow,
                "windowVisible": native.isVisible, "closeCallbacks": closeCount,
                "selectionLocation": text.selectedRange().location, "selectionLength": text.selectedRange().length,
                "textUTF16Count": text.string.utf16.count, "documentEdited": native.isDocumentEdited,
                "admissions": proxy.admissions,
                "preparations": p.preparations, "preparationsFinished": p.preparationsFinished,
                "deliveries": p.deliveries, "deliveriesFinished": p.deliveriesFinished,
                "peakPreparations": p.peakPreparations, "mainPreparation": p.mainPreparation,
                "offMainDelivery": p.offMainDelivery, "pending": state.pendingCount,
                "retainedWork": state.hasRetainedWork, "undoGroupingLevel": text.undoManager?.groupingLevel ?? -1,
                "undoAvailable": text.undoManager?.canUndo == true, "redoAvailable": text.undoManager?.canRedo == true,
                "unexpectedSaveCallbacks": unexpectedSaves, "facts": facts]
        }
    }
    @MainActor private final class Context {
        let events: Events
        let evidenceDirectory: URL?
        var capturedJSONC = false
        var readProjectConfiguration = false
        let originalMenu: NSMenu?
        let deadline = ContinuousClock.now + .seconds(120)
        let focusedCases: Set<String>
        var active: [Fixture] = [], results: [[String: Any]] = []
        var lastCleanup: [[String: Any]] = [], observedSaveCallbacks = 0
        init(evidenceDirectory: URL?, focusedCases: Set<String>) throws {
            self.evidenceDirectory = evidenceDirectory
            self.focusedCases = focusedCases
            originalMenu = NSApp.mainMenu
            if originalMenu == nil {
                let menu = NSMenu(), application = NSMenuItem(title: "Generated Line Commands", action: nil, keyEquivalent: "")
                application.submenu = NSMenu(); menu.addItem(application); NSApp.mainMenu = menu
            }
            events = try Events()
        }
        func make(_ label: String, value: TextDocumentValue, selection: NSRange) async throws -> Fixture {
            try need(active.count < 2, "maximum-two-generated-windows")
            let fixture = Fixture(label, value: value, selection: selection); active.append(fixture)
            try await fixture.start(); return fixture
        }
        func gateEntered(_ gate: PreparationHold) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            while !(await gate.entered) { try need(.now < deadline, "actual-off-main-preparation-held"); try await Task.sleep(for: .milliseconds(5)) }
        }
        func drain(_ f: Fixture) async throws {
            try await wait("actual-controller-task-and-queue-drain") {
                !f.surface.lineCommands.stateForVerification.hasRetainedWork && f.probe.snapshot.drained && !f.surface.find.isWorking
            }
            try await events.perform(); try await events.perform()
            try need(!f.surface.lineCommands.stateForVerification.hasRetainedWork && f.probe.snapshot.drained,
                     "event-fenced-controller-remains-drained")
            let p = f.probe.snapshot
            try need(p.preparations == p.deliveries && p.peakPreparations <= 1 && !p.mainPreparation && !p.offMainDelivery,
                     "one-off-main-preparation-native-delivery")
        }
        func cleanup() async -> Bool {
            var clean = true; lastCleanup = []
            for f in active { for gate in f.gates { await gate.release() }; if f.closeCount == 0 { f.owner.finishClose() } }
            for f in active {
                do {
                    try await drain(f)
                    try await wait("actual-owned-window-close-animation") { !f.native.isVisible }
                    try need(f.closeCount == 1 && !f.native.isVisible && f.surface.lineCommands.stateForVerification.isClosed,
                             "actual-owned-window-close-and-controller-drain")
                    try need(f.unexpectedSaves == 0, "no-Save-handler-invocation")
                } catch { clean = false }
                var record = f.diagnostics()
                record["closed"] = f.closeCount == 1 && !f.native.isVisible
                record["controllerClosed"] = f.surface.lineCommands.stateForVerification.isClosed
                lastCleanup.append(record); observedSaveCallbacks += f.unexpectedSaves
            }
            active.removeAll(); return clean
        }
        func check(_ name: String, value: TextDocumentValue, selection: NSRange,
                   body: (Fixture) async throws -> Void) async {
            guard focusedCases.isEmpty || focusedCases.contains(name) else { return }
            var failure: String?, diagnostic: [String: Any] = [:]
            do {
                try need(.now < deadline, "finite-suite-deadline-before-case")
                try need(events.unexpectedInputCount == 0, "unexpected-native-input-interference")
                let f = try await make(name, value: value, selection: selection)
                do {
                    try await body(f)
                    try need(events.unexpectedInputCount == 0, "unexpected-native-input-interference")
                } catch { failure = (error as? Failure)?.stage ?? "unclassified-native-error" }
                diagnostic = f.diagnostics()
            } catch {
                failure = (error as? Failure)?.stage ?? "fixture-setup-error"
                diagnostic = active.last?.diagnostics() ?? [:]
            }
            let clean = await cleanup()
            results.append(["case": name, "passed": failure == nil && clean, "failure": failure ?? "none",
                            "cleanup": clean, "observationsBeforeCleanup": diagnostic, "cleanupObservations": lastCleanup])
            print("EDITOR_LINE_CASE " + name + " " + (failure == nil && clean ? "PASS" : "FAIL") + " " + (failure ?? "none"))
        }
    }

    private static func focusCausal(_ c: Context, _ f: Fixture, fresh: Bool) async throws {
        let original = f.text.string, selection = f.text.selectedRange(), generation = f.surface.generation
        let gate = f.hold()
        try await c.events.perform { try f.send(0); try f.send(0) }
        try await c.gateEntered(gate)
        try need(f.surface.lineCommands.stateForVerification.pendingCount == 1, "one-command-queued-before-focus-transition")
        try await c.events.perform { try f.findFocus(); try need(f.native.makeFirstResponder(f.text), "document-focus-return") }
        try need(same(f.text.string, original) && f.text.selectedRange() == selection && f.surface.generation == generation,
                 "focus-causal-snapshot-unchanged")
        if fresh {
            try need(f.surface.lineCommands.stateForVerification.hasWorker && f.surface.lineCommands.stateForVerification.pendingCount == 0,
                     "cancelled-worker-retained-old-queue-cleared")
            try await c.events.perform { try f.send(2) }
            try need(f.surface.lineCommands.stateForVerification.pendingCount == 1, "fresh-command-queues-behind-cancelled-worker")
        }
        await gate.release(); try await c.drain(f)
        if fresh {
            try need(same(f.text.string, "B\nA") && f.text.selectedRange() == r(2) && f.edits == 1,
                     "new-epoch-command-uses-fresh-snapshot-once")
            try need(f.probe.snapshot.preparations == 2, "cancelled-then-one-fresh-preparation")
        } else {
            // EXACT causal assertion: retained pre-epoch inputs should fail here;
            // fixed inputs should pass. No snapshot/result is supplied by a hook.
            try need(same(f.text.string, original) && f.surface.generation == generation && f.edits == 0,
                     "transient-focus-held-work-must-not-edit")
            try need(f.text.selectedRange() == selection && f.probe.snapshot.preparations == 1,
                     "transient-focus-does-not-replay-queued-command")
        }
    }

    private static func cases(_ c: Context, causalOnly: Bool, typingOnly: Bool) async throws {
        let basic = try value("A\nB")
        if causalOnly {
            await c.check("transient-focus-causal", value: basic, selection: r(0)) { try await focusCausal(c, $0, fresh: false) }
            return
        }
        try comparedChangePlans()
        let conflict = "before\n<<<<<<<<< HEAD\nlocal 🧭\n||||||||| base\nold e\u{301}\n=========\nincoming\n>>>>>>>>> branch\nafter"
        let offset = (conflict as NSString).range(of: "<<<<<<<<<").location
        for (choice, expected) in [(EditorConflictMarkers.Resolution.current, "local 🧭\n"), (.incoming, "incoming\n"),
                                    (.both, "local 🧭\nincoming\n"), (.base, "old e\u{301}\n")] {
            guard case .replace(let edit) = EditorLineCommands.plan(.resolveConflict(choice), text: conflict,
                selection: r(offset), maximumBytes: 1_024) else { throw Failure(stage: "custom-width-diff3-plan") }
            try need(same((conflict as NSString).replacingCharacters(in: edit.range, with: edit.text),
                          "before\n" + expected + "after"), "custom-width-diff3-preserves-exact-utf16-and-surrounding-lines")
        }
        let twoWay = "<<<<<<<\na\n=======\nb\n>>>>>>>"
        try need(EditorConflictMarkers.scan(twoWay, index: .init(twoWay)).blocks.count == 1
            && EditorLineCommands.plan(.resolveConflict(.base), text: twoWay, selection: r(0), maximumBytes: 1_024)
                == .refused(.noCompleteConflict), "two-way-markers-have-no-base-choice")
        for malformed in ["<<<<<<<\na\n=======\nb\n>>>>>>>>", "<<<<<<<\na\n>>>>>>>\n", "<<<<<<<\n" + twoWay + "\n=======\n>>>>>>>\n"] {
            try need(EditorLineCommands.plan(.resolveConflict(.both), text: malformed, selection: r(0), maximumBytes: 1_024)
                == .refused(.noCompleteConflict), "malformed-or-nested-conflict-preserves-text")
        }
        await c.check("native-JSON-nested-pairs-and-owned-closing-skip", value: try value(""), selection: r(0)) { f in
            f.owner.selectLanguage(.json)
            // Each user gesture gets an actual application event. Combining
            // two insertions inside one event also combines native event Undo.
            try await c.events.perform { f.text.insertText("{", replacementRange: r(NSNotFound)) }
            try await wait("outer-pair-native-event-group-ended") { f.text.undoManager?.groupingLevel == 0 }
            try await c.events.perform { f.text.insertText("[", replacementRange: r(NSNotFound)) }
            try await wait("inner-pair-native-event-group-ended") { f.text.undoManager?.groupingLevel == 0 }
            try need(same(f.text.string, "{[]}") && f.text.selectedRange() == r(2)
                && f.edits == 2 && f.proxy.calls == 2, "nested-openings-are-two-native-pair-edits")
            try await c.events.perform { f.text.insertText("]", replacementRange: r(NSNotFound)) }
            try await c.events.perform { f.text.insertText("}", replacementRange: r(NSNotFound)) }
            try need(same(f.text.string, "{[]}") && f.text.selectedRange() == r(4)
                && f.edits == 2 && f.proxy.calls == 2, "owned-closing-keys-only-move-caret")
            guard let undo = f.text.undoManager else { throw Failure(stage: "paired-brackets-native-Undo") }
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, "{}"), "one-Undo-removes-complete-inner-pair")
            try await c.events.perform { undo.undo() }
            try need(f.text.string.isEmpty && !undo.canUndo, "second-Undo-removes-complete-outer-pair")
            try await c.events.perform { undo.redo() }
            try await c.events.perform { undo.redo() }
            try need(same(f.text.string, "{[]}") && !undo.canRedo, "pair-Redo-restores-native-text")
        }
        await c.check("native-JSON-quotes-opt-in-escapes-and-Undo", value: try value(""), selection: r(0)) { f in
            f.owner.selectLanguage(.jsonc)
            let quote = "\""
            guard let undo = f.text.undoManager else { throw Failure(stage: "JSON quote Undo") }
            try need(!f.text.completesJSONQuotes, "quote completion starts opt-in")
            try await c.events.perform { f.text.insertText(quote, replacementRange: r(NSNotFound)) }
            try await wait("native quote insertion group ended") { undo.groupingLevel == 0 }
            try need(same(f.text.string, quote), "disabled quote completion inserts one native character")
            try await c.events.perform { undo.undo() }
            var preferences = EditorPreferences()
            preferences.completesJSONBrackets = false
            preferences.completesJSONQuotes = true
            f.owner.applyEditorPreferences(preferences, pointSize: 13)
            try await c.events.perform { f.text.insertText(quote, replacementRange: r(NSNotFound)) }
            try await wait("native paired quote insertion group ended") { undo.groupingLevel == 0 }
            try need(same(f.text.string, quote + quote) && f.text.selectedRange() == r(1),
                "the separate quote setting adds a pair and an inner caret")
            try await c.events.perform { f.text.deleteBackward(nil) }
            try await wait("native paired quote removal group ended") { undo.groupingLevel == 0 }
            try need(f.text.string.isEmpty, "Backspace removes both still-owned empty quotes")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, quote + quote), "one Undo restores both quotes")
            try await c.events.perform { undo.undo() }
            try need(f.text.string.isEmpty, "one Undo of insertion restores the original text")
            try await c.events.perform { f.text.insertText(quote, replacementRange: r(NSNotFound)) }
            try await c.events.perform { f.text.insertText("\\", replacementRange: r(NSNotFound)) }
            try await c.events.perform { f.text.insertText(quote, replacementRange: r(NSNotFound)) }
            let escaped = quote + "\\" + quote + quote
            try need(same(f.text.string, escaped) && f.text.selectedRange() == r(3),
                "typing an escaped quote leaves the pair's closing quote owned")
            let generation = f.surface.generation
            try await c.events.perform { f.text.insertText(quote, replacementRange: r(NSNotFound)) }
            try need(same(f.text.string, escaped) && f.text.selectedRange() == r(4) && f.surface.generation == generation,
                "an unescaped quote skips the adjacent owned closer without an edit")
            try need(EditorBracketPairing.plan(quote, prefix: "// comment ", next: nil, ownsNextClose: false,
                language: .jsonc, enabled: true, jsonQuotes: true) == .native,
                "comments keep literal quote input")
        }
        await c.check("native-code-pair-context-provenance-and-Undo", value: try value(""), selection: r(0)) { f in
            f.text.completesCodeBrackets = true
            guard let undo = f.text.undoManager else { throw Failure(stage: "code-pair-native-Undo") }
            let languages: [TextSyntaxLanguage] = [.swift, .rust, .python, .javascript, .typescript, .c, .cpp, .objectiveC, .objectiveCPP, .css, .scss, .less]
            for language in languages {
                f.owner.selectLanguage(language)
                try await c.events.perform { f.text.insertText("(", replacementRange: r(NSNotFound)) }
                try await wait("code-pair-\(language.rawValue)-native-Undo-group") { undo.groupingLevel == 0 }
                try need(same(f.text.string, "()") && f.text.selectedRange() == r(1), "code-pair-\(language.rawValue)-opens-with-inner-caret")
                let generation = f.surface.generation
                try await c.events.perform { f.text.insertText(")", replacementRange: r(NSNotFound)) }
                try need(same(f.text.string, "()") && f.text.selectedRange() == r(2) && f.surface.generation == generation,
                    "code-pair-\(language.rawValue)-skips-only-owned-close")
                try await c.events.perform { undo.undo() }
                try need(f.text.string.isEmpty && !undo.canUndo, "code-pair-\(language.rawValue)-one-Undo")
            }
            try await c.events.perform { f.text.insertText("[", replacementRange: r(NSNotFound)) }
            try await wait("code-pair-before-deletion-group-ended") { undo.groupingLevel == 0 }
            try need(same(f.text.string, "[]"), "code-pair-square-brackets-complete")
            try await c.events.perform { f.text.deleteBackward(nil) }
            try need(f.text.string.isEmpty, "code-pair-Backspace-removes-owned-empty-pair")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, "[]"), "one-Undo-restores-code-pair-after-deletion")
            let line = "func render(_ value: Int) -> [Int] { return [value] } // generated source\n"
            let count = (EditorIndentation.lexicalInputLimit - 256) / line.utf16.count
            let prefix = String(repeating: line, count: count) + "let output = render"
            let boundedPair = EditorBracketPairing.plan("(", prefix: prefix, next: nil,
                ownsNextClose: false, language: .swift, enabled: true)
            try need(boundedPair == .insert("()", 41), "code-pairs-still-work-near-the-bounded-prefix-limit")
        }
        await c.check("native-optional-code-pairs-and-smart-Return", value: try value("let render = "), selection: r(13)) { f in
            f.owner.selectLanguage(.swift)
            try need(!f.text.completesCodeBrackets, "existing-editor-default-keeps-literal-code-brackets")
            try await c.events.perform { f.text.insertText("{", replacementRange: r(NSNotFound)) }
            try await wait("literal-brace-Undo-group-ended") { f.text.undoManager?.groupingLevel == 0 }
            try need(same(f.text.string, "let render = {"), "disabled-code-pairs-use-native-insertion")
            try await c.events.perform { f.text.undoManager?.undo() }
            f.text.completesCodeBrackets = true
            try await c.events.perform { f.text.insertText("{", replacementRange: r(NSNotFound)) }
            try await wait("code-pair-before-Return-group-ended") { f.text.undoManager?.groupingLevel == 0 }
            try need(same(f.text.string, "let render = {}") && f.text.selectedRange() == r(14), "enabled-code-brace-completes")
            try await c.events.perform { f.text.insertNewline(nil) }
            try await wait("code-pair-Return-Undo-group-ended") { f.text.undoManager?.groupingLevel == 0 }
            let expected = "let render = {\n    \n}"
            try need(same(f.text.string, expected) && f.text.selectedRange() == r(19), "code-pair-shares-smart-Return")
            try await c.events.perform { f.text.insertText("}", replacementRange: r(NSNotFound)) }
            try need(same(f.text.string, expected) && f.text.selectedRange().location == expected.utf16.count,
                "code-pair-can-skip-owned-close-after-empty-indentation")
            try await c.events.perform { f.text.undoManager?.undo() }
            try need(same(f.text.string, "let render = {}"), "one-Undo-removes-only-code-Return")
        }
        await c.check("native-pair-Backspace-native-Undo-and-provenance", value: try value(""), selection: r(0)) { f in
            f.owner.selectLanguage(.json)
            try await c.events.perform { f.text.insertText("{", replacementRange: r(NSNotFound)) }
            try await wait("pair-before-Backspace-event-ended") { f.text.undoManager?.groupingLevel == 0 }
            try await c.events.perform { f.text.deleteBackward(nil) }
            try need(f.text.string.isEmpty && f.text.selectedRange() == r(0) && f.edits == 2,
                "Backspace-removes-owned-empty-pair-in-one-edit")
            guard let undo = f.text.undoManager else { throw Failure(stage: "pair-Backspace-Undo") }
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, "{}"), "one-Undo-restores-complete-deleted-pair")
            try await c.events.perform { f.text.setSelectedRange(r(1)); f.text.deleteBackward(nil) }
            try need(same(f.text.string, "}"), "Undo-restored-unowned-close-is-not-deleted")
            try await c.events.perform { f.text.selectAll(nil); f.text.insertText("", replacementRange: r(NSNotFound)) }
            try await c.events.perform { f.text.insertText("[", replacementRange: r(NSNotFound)) }
            let generation = f.surface.generation, edits = f.edits
            f.proxy.deny = true
            try await c.events.perform { f.text.deleteBackward(nil) }
            try need(same(f.text.string, "[]") && f.edits == edits && f.surface.generation == generation,
                "denied-pair-Backspace-keeps-text-and-generation")
            f.proxy.deny = false; f.text.completesJSONBrackets = false
            try await c.events.perform { f.text.deleteBackward(nil) }
            try need(same(f.text.string, "]"), "disabled-pair-Backspace-uses-native-single-deletion")
        }
        await c.check("native-pair-Return-closing-skip-and-Undo", value: try value(""), selection: r(0)) { f in
            f.owner.selectLanguage(.jsonc)
            try await c.events.perform { f.text.insertText("{", replacementRange: r(NSNotFound)) }
            try await wait("pair-before-Return-native-event-group-ended") { f.text.undoManager?.groupingLevel == 0 }
            try await c.events.perform { f.text.insertNewline(nil) }
            try await wait("Return-native-event-group-ended") { f.text.undoManager?.groupingLevel == 0 }
            try need(same(f.text.string, "{\n    \n}") && f.text.selectedRange() == r(6) && f.edits == 2,
                "pair-and-Return-share-native-inner-caret")
            try await c.events.perform { f.text.insertText("}", replacementRange: r(NSNotFound)) }
            try need(same(f.text.string, "{\n    \n}") && f.text.selectedRange() == r(8) && f.edits == 2,
                "closing-key-crosses-only-empty-indentation-to-owned-close")
            guard let undo = f.text.undoManager else { throw Failure(stage: "pair-Return-Undo") }
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, "{}"), "one-Undo-removes-only-smart-Return")
            try await c.events.perform { undo.redo() }
            try need(same(f.text.string, "{\n    \n}"), "one-Redo-restores-complete-smart-Return")
            try await c.events.perform { undo.undo() }
            try await c.events.perform { f.text.setSelectedRange(r(1)); f.text.insertText("}", replacementRange: r(NSNotFound)) }
            try need(same(f.text.string, "{}}"), "Undo-discards-closing-provenance")
        }
        await c.check("native-leading-space-Backspace-Undo-preference-and-admission",
                      value: try value("{\n        \n}"), selection: r(10)) { f in
            f.owner.selectLanguage(.json)
            let original = f.text.string
            try await c.events.perform { f.text.deleteBackward(nil) }
            try need(same(f.text.string, "{\n    \n}") && f.text.selectedRange() == r(6) && f.edits == 1,
                "Backspace-removes-one-native-indent")
            guard let undo = f.text.undoManager else { throw Failure(stage: "indent-Backspace-Undo") }
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, original), "one-Undo-restores-indent")
            try await c.events.perform { undo.redo() }
            try need(same(f.text.string, "{\n    \n}"), "one-Redo-removes-indent")
            try await c.events.perform { f.text.setSelectedRange(r(6)) }
            let generation = f.surface.generation, edits = f.edits
            f.proxy.deny = true
            try await c.events.perform { f.text.deleteBackward(nil) }
            try need(same(f.text.string, "{\n    \n}") && f.edits == edits
                && f.surface.generation == generation && f.text.selectedRange() == r(6),
                "denied-unindent-keeps-native-text-and-caret")
            f.proxy.deny = false
            var preferences = EditorPreferences(); preferences.backspaceUnindents = false
            f.surface.applyEditorPreferences(preferences, pointSize: 13)
            try await c.events.perform { f.text.deleteBackward(nil) }
            try need(same(f.text.string, "{\n   \n}") && f.text.selectedRange() == r(5),
                "Backspace-opt-out-deletes-one-space")
            preferences.backspaceUnindents = true; f.surface.applyEditorPreferences(preferences, pointSize: 13)
            try await c.events.perform { f.text.deleteBackward(nil) }
            try need(same(f.text.string, "{\n\n}") && f.text.selectedRange() == r(2),
                "partial-indent-returns-to-previous-stop")
            try need(EditorIndentation.backspaceRange(in: "\t    " as NSString, selection: r(5), preferences: .fresh) == nil
                && EditorIndentation.backspaceRange(in: "word    " as NSString, selection: r(8), preferences: .fresh) == nil
                && EditorIndentation.backspaceRange(in: "    " as NSString, selection: r(2, 2), preferences: .fresh) == nil
                && EditorIndentation.backspaceRange(in: String(repeating: " ", count: 1025) as NSString,
                    selection: r(1025), preferences: .fresh) == nil,
                "mixed-content-selection-and-long-lookbehind-stay-native")
            try await c.events.perform { f.text.insertText("    ", replacementRange: r(2)) }
            f.owner.selectLanguage(.plain)
            try await c.events.perform { f.text.deleteBackward(nil) }
            try need(same(f.text.string, "{\n   \n}"), "plain-text-keeps-single-character-deletion")
        }
        for transition in ["selection", "language"] {
            await c.check("native-pair-provenance-invalidated-by-" + transition, value: try value(""), selection: r(0)) { f in
                f.owner.selectLanguage(.json)
                try await c.events.perform { f.text.insertText("{", replacementRange: r(NSNotFound)) }
                try await c.events.perform {
                    if transition == "selection" { f.text.setSelectedRange(r(0)); f.text.setSelectedRange(r(1)) }
                    else { f.owner.selectLanguage(.plain); f.owner.selectLanguage(.json) }
                    f.text.insertText("}", replacementRange: r(NSNotFound))
                }
                try need(same(f.text.string, "{}}") && f.edits == 2, "stale-pair-provenance-never-swallows-closing-input")
            }
        }
        await c.check("native-pair-opt-out-and-admission-denial", value: try value(""), selection: r(0)) { f in
            f.owner.selectLanguage(.json); f.proxy.deny = true
            try await c.events.perform { f.text.insertText("{", replacementRange: r(NSNotFound)) }
            try need(f.text.string.isEmpty && f.text.selectedRange() == r(0) && f.edits == 0
                && f.text.undoManager?.canUndo == false, "denied-pair-does-not-publish-text-caret-or-Undo")
            var preferences = EditorPreferences(); preferences.completesJSONBrackets = false
            f.surface.applyEditorPreferences(preferences, pointSize: 13); f.proxy.deny = false
            try await c.events.perform { f.text.insertText("{", replacementRange: r(NSNotFound)) }
            try need(same(f.text.string, "{") && f.edits == 1, "disabled-completion-keeps-native-opening-input")
        }
        await c.check("native-pair-preserves-selected-text-and-existing-close-intent", value: try value("{}"), selection: r(1)) { f in
            f.owner.selectLanguage(.json)
            try await c.events.perform { f.text.insertText("}", replacementRange: r(NSNotFound)) }
            try need(same(f.text.string, "{}}"), "unowned-document-close-does-not-skip")
            try await c.events.perform { f.text.selectAll(nil); f.text.insertText("[", replacementRange: r(NSNotFound)) }
            try need(same(f.text.string, "["), "selected-text-is-native-replacement-without-pairing")
        }
        await c.check("native-pair-closing-inside-string-and-marked-input", value: try value(""), selection: r(0)) { f in
            f.owner.selectLanguage(.json)
            try await c.events.perform { f.text.insertText("{", replacementRange: r(NSNotFound)) }
            try await c.events.perform { f.text.insertText("\"", replacementRange: r(NSNotFound)) }
            try await c.events.perform { f.text.insertText("}", replacementRange: r(NSNotFound)) }
            try need(same(f.text.string, "{\"}}") && f.edits == 3 && f.text.selectedRange() == r(3),
                "owned-close-inside-new-string-is-literal-input")
            try await c.events.perform {
                f.text.setMarkedText("[", selectedRange: r(1), replacementRange: r(0, 4))
            }
            try need(f.text.hasMarkedText() && same(f.text.string, "["), "marked-bracket-does-not-complete")
            try await c.events.perform { f.text.unmarkText() }
        }
        await c.check("native-JSON-smart-Return-one-Undo-Redo", value: try value("  \"🧭\": [   ]"), selection: r(9)) { f in
            f.owner.selectLanguage(.json)
            try await c.events.perform { f.text.insertNewline(nil) }
            let expanded = "  \"🧭\": [\n      \n  ]"
            try need(same(f.text.string, expanded) && f.text.selectedRange() == r(16)
                && f.edits == 1 && f.proxy.calls == 1, "smart-Return-native-single-edit-inner-caret")
            guard let undo = f.text.undoManager else { throw Failure(stage: "smart-Return-Undo-manager") }
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, "  \"🧭\": [   ]") && !undo.canUndo && undo.canRedo,
                "smart-Return-one-Undo-exact-original")
            try await c.events.perform { undo.redo() }
            try need(same(f.text.string, expanded) && f.text.selectedRange() == r(16)
                && !undo.canRedo, "smart-Return-one-Redo-restores-inner-caret")
        }
        let twoSpaceFile = "{\n  \"first\": 1,\n  \"second\": 2,\n  \"nested\": {}\n}\n"
        let indentCaret = NSMaxRange((twoSpaceFile as NSString).range(of: "{}")) - 1
        try need(EditorIndentation.detectStyle(in: "root:\n\tfirst\n\t\tchild\n\tlast\n") == .tabs
            && EditorIndentation.detectStyle(in: "root:\n        first\n        second\n        last\n") == .spaces(8)
            && EditorIndentation.detectStyle(in: "root:\n  first\n  second\n  last\n\tchild\n") == nil
            && EditorIndentation.detectStyle(in: "root:\n    first\n    second\n") == nil,
            "indentation-detects-clear-style-and-keeps-mixed-or-short-files-on-defaults")
        await c.check("native-document-indentation-choice-and-Return", value: try value(twoSpaceFile), selection: r(indentCaret)) { f in
            f.owner.selectLanguage(.json)
            f.owner.update(displayName: "Generated Indentation.json", dirty: false, status: "Ready",
                documentFormat: f.surface.documentFormat, canSave: false, working: false, canReload: false, needsRecovery: false)
            let generation = f.surface.generation
            let button = UIVerification.viewTree(from: f.native.contentView!).compactMap { $0 as? NSButton }
                .first { $0.accessibilityIdentifier() == "editor-indentation" }
            try need(f.surface.usesDetectedIndentation && f.surface.indentationPreferences.columns == 2 && button?.title == "2 spaces",
                "editor-reports-detected-indentation-on-open")
            @MainActor func choose(_ choice: EditorIndentationChoice) throws {
                guard let item = UIVerification.menuItem("Edit", "Lines", choice.title), let action = item.action else {
                    throw Failure(stage: "native-indentation-command")
                }
                try need(f.owner.validateUserInterfaceItem(item) && NSApp.sendAction(action, to: f.owner, from: item),
                    "native-indentation-menu-delivery-" + choice.title)
            }
            try await c.events.perform {
                try choose(.eightSpaces)
                var preferences = EditorPreferences()
                preferences.matchesFileIndentation = false
                preferences.indentation.insertion = .tabs
                f.owner.applyEditorPreferences(preferences, pointSize: 13)
                try need(f.surface.indentationPreferences.columns == 8 && button?.title == "8 spaces",
                    "explicit-document-indentation-survives-settings-changes")
                try choose(.settings)
                try need(f.surface.indentationPreferences.insertion == .tabs && button?.title == "Tabs",
                    "using-editor-settings-restores-explicit-global-style")
                try choose(.matchFile)
                try need(f.surface.indentationPreferences.columns == 2 && button?.title == "2 spaces"
                    && f.text.string == twoSpaceFile && f.text.selectedRange() == r(indentCaret)
                    && f.surface.generation == generation && f.edits == 0 && f.text.undoManager?.canUndo == false,
                    "indentation-choices-do-not-replace-existing-text-or-Undo")
            }
            try await c.events.perform { f.text.insertNewline(nil) }
            let expected = (twoSpaceFile as NSString).replacingCharacters(in: r(indentCaret), with: "\n    \n  ")
            try need(f.text.string == expected && f.edits == 1 && f.text.selectedRange() == r(indentCaret + 5),
                "native-Return-matches-the-reused-two-space-indent")
            guard let undo = f.text.undoManager else { throw Failure(stage: "detected-style-Undo-manager") }
            try await c.events.perform { undo.undo() }
            try need(f.text.string == twoSpaceFile && !undo.canUndo && undo.canRedo && button?.title == "2 spaces",
                "detected-style-keeps-one-Undo-and-remains-stable-while-editing")
            if let evidence = c.evidenceDirectory {
                try await f.presentCurrentSyntax(.json)
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-file-indentation.png"))
            }
        }
        let projectDraft = "body\n"
        await c.check("native-project-editorconfig-indentation", value: try value(projectDraft), selection: r(5)) { f in
            let tabs = EditorIndentationPreferences(columns: 4, insertion: .tabs, continuesIndentation: true, tabColumns: 8)
            let tabPlan = EditorIndentation.plan(.indent, text: "    value", selection: r(4),
                preferences: tabs, maximumBytes: 64)
            try need(tabPlan == .replace(.init(range: r(0, 4), text: "\t", selection: r(1))),
                "Project Tab reaches the next indent step and combines spaces into a hard tab")
            let splitMargin = EditorIndentation.plan(.indent, text: "  \tvalue", selection: r(2),
                preferences: tabs, maximumBytes: 64)
            try need(splitMargin == .replace(.init(range: r(0, 3), text: "    \t  ", selection: r(4))),
                "Indent inside a mixed margin moves the caret and remaining indentation four-column aligned")
            let block = "\tvalue\n\t    other"
            let outdent = EditorIndentation.plan(.outdent, text: block, selection: r(0, block.utf16.count),
                preferences: tabs, maximumBytes: 64)
            let outdented = "    value\n\tother"
            try need(outdent == .replace(.init(range: r(0, block.utf16.count), text: outdented,
                selection: r(0, outdented.utf16.count))), "Project outdent respects the smaller indent step on every selected line")
            guard let evidence = c.evidenceDirectory else { throw Failure(stage: "Project fixture directory") }
            let project = evidence.deletingLastPathComponent().appendingPathComponent("Generated Indentation", isDirectory: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            let rules = "root = true\n[*.txt]\nindent_style = space\nindent_size = 3\ntab_width = 6\n"
            try Data(rules.utf8).write(to: project.appendingPathComponent(".editorconfig"), options: .withoutOverwriting)
            let file = project.appendingPathComponent("Draft.txt")
            let binding = TextDocumentBinding()
            f.owner.diskComparisonSource = {
                .init(reference: .local(file), name: "Draft.txt", draftBinding: binding) {
                    throw Failure(stage: "The indentation command should not request document bytes")
                }
            }
            f.owner.projectIndentationFolderForVerification = project
            f.owner.update(displayName: "Draft.txt", dirty: false, status: "Ready", documentFormat: f.surface.documentFormat,
                canSave: false, working: false, canReload: false, needsRecovery: false, location: .local(file))
            let generation = f.surface.generation
            guard let menu = UIVerification.menuItem("Edit", "Lines", "Use Project Indentation…"),
                  let action = menu.action, let undo = f.text.undoManager else { throw Failure(stage: "Project indentation menu") }
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(menu) && NSApp.sendAction(action, to: f.owner, from: menu),
                    "Dispatch the local project indentation action")
            }
            try await wait("Project settings applied") { f.surface.usesProjectIndentation }
            c.readProjectConfiguration = true
            try need(f.surface.indentationPreferences.columns == 3 && f.surface.indentationPreferences.tabStopColumns == 6
                && f.surface.indentationPreferences.insertion == .spaces
                && f.surface.generation == generation && f.text.string == projectDraft && f.edits == 0 && !undo.canUndo,
                "Project preferences change indentation without editing the draft")
            try await c.events.perform { f.native.sendEvent(UIVerification.key("\t", code: 48, flags: [], window: f.native)) }
            try need(f.text.string == projectDraft + "   " && f.edits == 1, "Native Tab follows EditorConfig width")
            try await c.events.perform { undo.undo() }
            try need(f.text.string == projectDraft && f.surface.usesProjectIndentation && !undo.canUndo,
                "Undo removes the text change, leaving the project preference")
            f.surface.chooseIndentation(.settings)
            try need(!f.surface.usesProjectIndentation, "Use Editor Settings clears the transient project preference")
        }
        let projectWhitespaceDraft = "  café 💡 \t\n\tkeep  "
        let cleanedWhitespace = "  café 💡\n\tkeep\n"
        let selectedWord = (projectWhitespaceDraft as NSString).range(of: "keep")
        let projectWhitespaceFormat = TextDocumentFormat(bom: true, lineEnding: .crlf)
        await c.check("native-project-editorconfig-whitespace", value: try .edited(projectWhitespaceDraft, format: projectWhitespaceFormat),
                      selection: selectedWord) { f in
            guard let evidence = c.evidenceDirectory else { throw Failure(stage: "Project fixture directory") }
            let project = evidence.deletingLastPathComponent().appendingPathComponent("Generated Whitespace", isDirectory: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            try Data("root = true\n[*.txt]\ntrim_trailing_whitespace = true\ninsert_final_newline = true\n".utf8)
                .write(to: project.appendingPathComponent(".editorconfig"), options: .withoutOverwriting)
            let file = project.appendingPathComponent("Draft.txt")
            let binding = TextDocumentBinding()
            f.owner.diskComparisonSource = {
                .init(reference: .local(file), name: "Draft.txt", draftBinding: binding) {
                    throw Failure(stage: "The whitespace command should use the in-memory draft")
                }
            }
            f.owner.projectIndentationFolderForVerification = project
            f.owner.update(displayName: "Draft.txt", dirty: false, status: "Ready", documentFormat: f.surface.documentFormat,
                canSave: false, working: false, canReload: false, needsRecovery: false, location: .local(file))
            guard let menu = UIVerification.menuItem("Edit", "Lines", "Apply Project Whitespace…"),
                  let action = menu.action, let undo = f.text.undoManager else { throw Failure(stage: "Project whitespace menu") }
            @MainActor func review() async throws -> NSWindow {
                try await c.events.perform {
                    try need(f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(menu)
                        && NSApp.sendAction(action, to: f.owner, from: menu), "Dispatch project whitespace")
                }
                try await wait("Review project whitespace") { f.native.attachedSheet?.title == "Apply Project Whitespace" }
                guard let sheet = f.native.attachedSheet else { throw Failure(stage: "Project whitespace review closed") }
                return sheet
            }
            let cancelled = try await review()
            try await c.events.perform { cancelled.sendEvent(UIVerification.key("\u{1B}", code: 53, flags: [], window: cancelled)) }
            try await wait("Cancel project whitespace") { f.native.attachedSheet == nil && f.owner.validateUserInterfaceItem(menu) }
            try need(same(f.text.string, projectWhitespaceDraft) && f.edits == 0 && !undo.canUndo, "Cancel preserves the draft")
            let accepted = try await review()
            try await c.events.perform { accepted.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: accepted)) }
            try await wait("Apply project whitespace") { f.native.attachedSheet == nil && same(f.text.string, cleanedWhitespace) }
            c.readProjectConfiguration = true
            try need(f.edits == 1 && f.text.selectedRange() == (cleanedWhitespace as NSString).range(of: "keep")
                && f.surface.documentFormat == projectWhitespaceFormat && undo.undoActionName == "Apply Project Whitespace",
                "One edit preserves indentation, selection and CRLF/BOM")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, projectWhitespaceDraft) && !undo.canUndo, "One Undo restores the original whitespace")
            let empty = try EditorProjectWhitespaceEdit.plan(in: "", selection: r(0), trimTrailing: true, finalNewline: true)
            let noEnding = try EditorProjectWhitespaceEdit.plan(in: "One  \n\n", selection: r(7), trimTrailing: true, finalNewline: false)
            try need(empty == nil && noEnding?.replacement.text == "One" && noEnding?.replacement.selection == r(3),
                "Empty drafts stay empty and an explicit false removes terminal line breaks")
        }
        let xmlOpening = "<root xmlns:sample=\"urn:sample\">\n  <sample:row marker=\">\">"
        let xmlClosing = "</sample:row>\n</root>"
        let xml = xmlOpening + " \t " + xmlClosing
        let xmlCaret = xmlOpening.utf16.count
        await c.check("native-XML-smart-Return-one-Undo-Redo", value: try value(xml), selection: r(xmlCaret)) { f in
            f.owner.selectLanguage(.xml)
            try await c.events.perform { f.text.insertNewline(nil) }
            let expanded = xmlOpening + "\n      \n  " + xmlClosing
            try need(same(f.text.string, expanded) && f.text.selectedRange() == r(xmlCaret + 7)
                && f.edits == 1 && f.proxy.calls == 1, "XML Return nests a verified pair with one native edit")
            guard let undo = f.text.undoManager else { throw Failure(stage: "XML Return Undo manager") }
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, xml) && !undo.canUndo && undo.canRedo, "Undo restores the original whitespace and tags")
            try await c.events.perform { undo.redo() }
            try need(same(f.text.string, expanded) && f.text.selectedRange() == r(xmlCaret + 7)
                && !undo.canRedo, "Redo restores the complete edit and inner caret")
        }
        let xmlControls = [("<item>", "</other>"), ("<item/>", "</item>"), ("<!-- <item>", "</item> -->"),
                           ("<![CDATA[<item>", "</item>]]>"), ("<data value='<item>", "</item>' />"),
                           ("<item>", "actual content</item>")]
        for (prefix, suffix) in xmlControls {
            let plan = EditorIndentation.plan(.newline, text: prefix + suffix, selection: r(prefix.utf16.count),
                preferences: .fresh, maximumBytes: 4096, language: .xml)
            try need(plan == .native, "XML Return leaves unmatched tags, literal text and existing content native")
        }
        let xmlDisabled = EditorIndentation.plan(.newline, text: "<item></item>", selection: r(6),
            preferences: .fresh, maximumBytes: 4096, language: .xml, indentsCodeBlocks: false)
        try need(xmlDisabled == .native, "XML Return respects the code indentation preference")
        let tabbedXML = EditorIndentation.plan(.newline, text: "\t<outer>\n\t  <inner\n\tattr='yes'></inner>\n\t</outer>",
            selection: r("\t<outer>\n\t  <inner\n\tattr='yes'>".utf16.count),
            preferences: .init(columns: 4, insertion: .tabs, continuesIndentation: true), maximumBytes: 4096, language: .xml)
        guard case .replace(let xmlEdit) = tabbedXML else { throw Failure(stage: "Multiline XML indentation") }
        try need(xmlEdit.text == "\n\t  \t\n\t  ", "XML Return reuses the opening tag's indent and the preferred unit")
        for (name, source, columns) in [
            ("mapping-in-sequence", "routes:\n  - \"🧭\":", 8),
            ("explicit-scalar", "routes:\n  title: >2- # keep the header", 4),
            ("sequence-scalar", "routes:\n  - |1", 3)
        ] {
            let caret = source.utf16.count
            await c.check("native-YAML-Return-" + name, value: try value(source), selection: r(caret)) { f in
                f.owner.selectLanguage(.yaml)
                var preferences = EditorPreferences()
                preferences.indentation = .legacy
                f.owner.applyEditorPreferences(preferences, pointSize: 13)
                try await c.events.perform { f.text.insertNewline(nil) }
                let expected = source + "\n" + String(repeating: " ", count: columns)
                try need(same(f.text.string, expected) && f.text.selectedRange() == r(caret + columns + 1)
                    && f.edits == 1, "YAML Return indents with grammar-compatible spaces")
                guard let undo = f.text.undoManager else { throw Failure(stage: "YAML Return Undo") }
                try await c.events.perform { undo.undo() }
                try need(same(f.text.string, source) && !undo.canUndo && undo.canRedo, "One Undo restores the YAML header")
                preferences.indentsCodeBlocks = false
                f.owner.applyEditorPreferences(preferences, pointSize: 13)
                try await c.events.perform { f.text.setSelectedRange(r(caret)); f.text.insertNewline(nil) }
                try need(same(f.text.string, source + "\n"), "The shared preference disables structural YAML indentation")
            }
        }
        for (draft, continued) in [("root: [\n  x:", "  "), ("  url: https://example.invalid", "  "),
                                    ("message: |\n    title:", "    "), ("\tkey:", "\t")] {
            guard case .replace(let edit) = EditorIndentation.plan(.newline, text: draft, selection: r(draft.utf16.count),
                preferences: .fresh, maximumBytes: 4096, language: .yaml) else {
                throw Failure(stage: "ordinary YAML indentation control")
            }
            try need(edit.text == "\n" + continued, "Unconfirmed YAML structure keeps the existing indentation")
        }
        for (name, source, expected) in [
            ("scalar-sibling", "routes:\n  - Arrival 🧭 # verified", "routes:\n  - Arrival 🧭 # verified\n  - "),
            ("aligned-mapping", "routes:\n  - name: Arrival", "routes:\n  - name: Arrival\n    "),
            ("ends-empty-item", "routes:\n  - Arrival\n  - ", "routes:\n  - Arrival\n  ")
        ] {
            await c.check("native-YAML-Return-" + name, value: try value(source), selection: r(source.utf16.count)) { f in
                f.owner.selectLanguage(.yaml)
                try await c.events.perform { f.text.insertNewline(nil) }
                try need(same(f.text.string, expected) && f.text.selectedRange() == r(expected.utf16.count)
                    && f.edits == 1 && f.proxy.calls == 1, "YAML Return produces one exact native sequence edit")
                guard let undo = f.text.undoManager else { throw Failure(stage: "YAML sequence Return Undo") }
                try await c.events.perform { undo.undo() }
                try need(same(f.text.string, source) && !undo.canUndo && undo.canRedo,
                    "One Undo restores the exact YAML item")
                try await c.events.perform { undo.redo() }
                try need(same(f.text.string, expected) && f.text.selectedRange() == r(expected.utf16.count),
                    "Redo restores the YAML sequence continuation and caret")
            }
        }
        for (draft, position, enabled, ordinary) in [
            ("body: |\n  - literal", nil, true, "  "),
            ("open: [\n  - literal", nil, true, "  "),
            ("- \"open\n  - literal", nil, true, "  "),
            ("  - \"open", nil, true, "  "),
            ("  - # keep this note", nil, true, "  "),
            ("  -42", nil, true, "  "),
            ("  - split here", 8, true, "  "),
            ("  - item", nil, false, "  ")
        ] as [(String, Int?, Bool, String)] {
            guard case .replace(let edit) = EditorIndentation.plan(.newline, text: draft,
                selection: r(position ?? draft.utf16.count), preferences: .fresh, maximumBytes: 4096,
                language: .yaml, indentsCodeBlocks: enabled) else { throw Failure(stage: "YAML sequence fallback") }
            try need(edit.text == "\n" + ordinary && edit.range.length == 0,
                "Plain text, open syntax and opted-out YAML keep the current indentation")
        }
        for (name, source, expected) in [
            ("tasks", "  - [X] Complete 🧭", "  - [X] Complete 🧭\n  - [ ] "),
            ("ordered", "008) Item", "008) Item\n009) "),
            ("ends-empty-item", "- Previous\n- [ ] ", "- Previous\n")
        ] {
            await c.check("native-Markdown-Return-" + name, value: try value(source), selection: r(source.utf16.count)) { f in
                f.owner.selectLanguage(.markdown)
                try await c.events.perform { f.text.insertNewline(nil) }
                try need(same(f.text.string, expected) && f.text.selectedRange() == r(expected.utf16.count)
                    && f.edits == 1 && f.proxy.calls == 1, "Markdown Return produces one exact native edit")
                guard let undo = f.text.undoManager else { throw Failure(stage: "Markdown Return Undo") }
                try await c.events.perform { undo.undo() }
                try need(same(f.text.string, source) && !undo.canUndo && undo.canRedo, "One Undo restores the list source")
                try await c.events.perform { undo.redo() }
                try need(same(f.text.string, expected) && f.text.selectedRange() == r(expected.utf16.count),
                    "Redo restores the continuation and caret")
            }
        }
        let markdownControls: [(String, Int?, Bool)] = [
            ("```sh\n- literal", nil, true), ("~~~~\n~~~\n- literal", nil, true),
            ("- - -", nil, true), ("- split here", 4, true),
            ("- one", nil, false), ("1234567890. ordinary", nil, true)
        ]
        for (source, position, enabled) in markdownControls {
            let result = EditorIndentation.plan(.newline, text: source, selection: r(position ?? source.utf16.count),
                preferences: .fresh, maximumBytes: 4096, language: .markdown, indentsCodeBlocks: enabled)
            try need(result == .native, "Markdown Return leaves code, thematic breaks, partial lines and opted-out lists native")
        }
        let afterFence = "~~~\n- code\n~~~\n+ item"
        guard case .replace(let continuation) = EditorIndentation.plan(.newline, text: afterFence, selection: r(afterFence.utf16.count),
            preferences: .fresh, maximumBytes: 4096, language: .markdown) else { throw Failure(stage: "Markdown fence boundary") }
        try need(continuation.text == "\n+ ", "List continuation resumes after the confirmed closing fence")
        for (language, indent, marker) in [(TextSyntaxLanguage.swift, "    ", "///"), (.rust, "\t", "//!")] {
            let line = indent + marker + " Explains 🧭"
            let following = "\n" + indent + "// Next line"
            let source = line + following
            let continued = line + "\n" + indent + marker + " "
            await c.check("native-doc-comment-Return-" + language.rawValue, value: try value(source),
                          selection: r(line.utf16.count)) { f in
                f.owner.selectLanguage(language)
                try await c.events.perform { f.text.insertNewline(nil) }
                try need(same(f.text.string, continued + following)
                    && f.text.selectedRange() == r(continued.utf16.count) && f.edits == 1 && f.proxy.calls == 1,
                    "Return continues a documentation comment in one native edit")
                guard let undo = f.text.undoManager else { throw Failure(stage: "Doc comment Return Undo") }
                try await c.events.perform { undo.undo() }
                try need(same(f.text.string, source) && !undo.canUndo && undo.canRedo, "One Undo restores the documentation line")
                try await c.events.perform { undo.redo() }
                try need(same(f.text.string, continued + following) && f.text.selectedRange() == r(continued.utf16.count),
                    "Redo restores the comment marker and caret")
                let ended = line + "\n" + indent
                try await c.events.perform { f.text.insertNewline(nil) }
                try need(same(f.text.string, ended + following) && f.text.selectedRange() == r(ended.utf16.count),
                    "Return on an empty marker ends the comment and keeps indentation")
                try await c.events.perform { undo.undo() }
                try need(same(f.text.string, continued + following), "Undo restores the empty documentation marker")
            }
        }
        let docCommentControls: [(String, TextSyntaxLanguage, Int?, Bool)] = [
            ("let sample = \"\"\"\n/// Quoted", .swift, nil, true),
            ("/*\n/// Ordinary block body", .rust, nil, true), ("//// Divider", .rust, nil, true),
            ("// Ordinary", .swift, nil, true), ("let x = 1 /// Inline", .swift, nil, true),
            ("/// Leave the rest on this line", .swift, 8, true),
            ("/// Preference off", .swift, nil, false)
        ]
        for (source, language, position, enabled) in docCommentControls {
            let plan = EditorIndentation.plan(.newline, text: source, selection: r(position ?? source.utf16.count),
                preferences: .fresh, maximumBytes: 4096, language: language, indentsCodeBlocks: enabled)
            try need(plan == .native, "Ordinary, quoted, partial and opted-out lines leave Return native")
        }
        for (language, source, cursor, inserted) in [
            (TextSyntaxLanguage.swift, "func sample() {}", "func sample() {", "\n    \n"),
            (.python, "async def sample(\n    name: str\n):", "async def sample(\n    name: str\n):", "\n    "),
            (.rust, "fn sample<'a>(value: &'a str) {}", "fn sample<'a>(value: &'a str) {", "\n    \n"),
            (.javascript, "const invoke = () => {}", "const invoke = () => {", "\n    \n"),
            (.typescript, "interface Sample {}", "interface Sample {", "\n    \n"),
            (.c, "int sample(void) {}", "int sample(void) {", "\n    \n"),
            (.cpp, "namespace Sample {}", "namespace Sample {", "\n    \n"),
            (.objectiveC, "- (void)sample {}", "- (void)sample {", "\n    \n"),
            (.objectiveCPP, "void Sample::invoke() {}", "void Sample::invoke() {", "\n    \n"),
            (.go, "func example() {}", "func example() {", "\n    \n"),
            (.css, ".sample {}", ".sample {", "\n    \n")
        ] {
            let caret = cursor.utf16.count
            let expected = cursor + inserted + String(source.dropFirst(cursor.count))
            await c.check("native-\(language.rawValue)-block-Return", value: try value(source), selection: r(caret)) { f in
                f.owner.selectLanguage(language)
                try await c.events.perform { f.text.insertNewline(nil) }
                try need(same(f.text.string, expected) && f.text.selectedRange() == r(caret + 5)
                    && f.edits == 1, "code-block-Return-one-native-edit")
                guard let undo = f.text.undoManager else { throw Failure(stage: "code-block-Return-Undo-manager") }
                try await c.events.perform { undo.undo() }
                try need(same(f.text.string, source) && undo.canRedo, "code-block-Return-restores-original")
                try await c.events.perform { undo.redo() }
                try need(same(f.text.string, expected) && f.text.selectedRange() == r(caret + 5), "code-block-Return-restores-caret")
            }
        }
        let rustRaw = "let data = r#\"generated {}\"#;"
        let rustOpening = (rustRaw as NSString).range(of: "{").location + 1
        await c.check("native-Rust-Return-preserves-raw-string-braces", value: try value(rustRaw), selection: r(rustOpening)) { f in
            f.owner.selectLanguage(.rust)
            try await c.events.perform { f.text.insertNewline(nil) }
            let expected = (rustRaw as NSString).replacingCharacters(in: r(rustOpening), with: "\n")
            try need(same(f.text.string, expected) && f.text.selectedRange() == r(rustOpening + 1)
                && f.edits == 1, "Rust-raw-string-gets-ordinary-newline")
        }
        await c.check("native-smart-Return-denial-preserves-selection", value: try value("{}"), selection: r(1)) { f in
            f.owner.selectLanguage(.json); f.proxy.deny = true
            let generation = f.surface.generation
            try await c.events.perform { f.text.insertNewline(nil) }
            try need(same(f.text.string, "{}") && f.text.selectedRange() == r(1) && f.edits == 0
                && f.surface.generation == generation && f.proxy.calls == 1 && f.text.undoManager?.canUndo == false,
                "denied-smart-Return-keeps-buffer-caret-generation-Undo")
        }
        await c.check("native-smart-Return-legacy-default-and-explicit-opt-out", value: try value("{}"), selection: r(1)) { f in
            f.owner.selectLanguage(.json)
            var preferences = EditorPreferences(); preferences.indentation = .legacy
            f.surface.applyEditorPreferences(preferences, pointSize: 13)
            try await c.events.perform { f.text.insertNewline(nil) }
            try await wait("legacy-JSON-Return-native-event-group-ended") { f.text.undoManager?.groupingLevel == 0 }
            try need(same(f.text.string, "{\n\t\n}") && f.text.selectedRange() == r(3) && f.edits == 1
                && f.surface.indentationPreferences == .legacy,
                "legacy-continuation-off-keeps-choice-and-gets-new-JSON-block-default")
            guard let undo = f.text.undoManager else { throw Failure(stage: "legacy-JSON-Return-Undo") }
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, "{}") && !undo.canUndo, "legacy-JSON-Return-is-one-native-Undo")
            preferences.indentsJSONBlocks = false
            f.surface.applyEditorPreferences(preferences, pointSize: 13)
            try await c.events.perform { f.text.setSelectedRange(r(1)); f.text.insertNewline(nil) }
            try need(same(f.text.string, "{\n}") && f.text.selectedRange() == r(2) && f.edits == 3
                && f.surface.indentationPreferences == .legacy && !f.text.indentsJSONBlocks,
                "explicit-new-JSON-opt-out-keeps-native-newline-with-old-continuation-off")
        }
        await c.check("smart-Return-discards-held-line-command", value: try value("{}"), selection: r(1)) { f in
            f.owner.selectLanguage(.json)
            let gate = f.hold()
            try await c.events.perform { try f.send(0); try f.send(0) }; try await c.gateEntered(gate)
            try await c.events.perform { f.text.insertNewline(nil) }
            let generation = f.surface.generation
            await gate.release(); try await c.drain(f)
            try need(same(f.text.string, "{\n    \n}") && f.text.selectedRange() == r(6)
                && f.edits == 1 && f.surface.generation == generation && f.probe.snapshot.preparations == 1,
                "Return-does-not-deliver-or-replay-stale-prepared-lines")
        }
        if typingOnly { return }
        let repeated = "gain 😀 gain GAIN gain"
        await c.check("native-select-next-occurrence-and-replace", value: try value(repeated), selection: r(1)) { f in
            f.owner.update(displayName: "Generated Occurrences.txt", dirty: false, status: "Ready",
                           documentFormat: f.surface.documentFormat, canSave: false, working: false,
                           canReload: false, needsRecovery: false)
            guard let command = UIVerification.menuItem("Edit", "Selection", "Select Next Occurrence"), let action = command.action,
                  let replace = UIVerification.menuItem("Edit", "Selection", "Replace Selected Occurrences…"), let change = replace.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "occurrence-commands") }
            try need(command.keyEquivalent == "d" && command.keyEquivalentModifierMask == .command
                && replace.keyEquivalent == "d" && replace.keyEquivalentModifierMask == [.option, .command]
                && !f.owner.validateUserInterfaceItem(replace), "occurrence-command-key-equivalents-and-initial-admission")
            let matches = [r(0, 4), r(8, 4), (repeated as NSString).range(of: "gain", options: .backwards)]
            let generation = f.surface.generation
            for count in 1...2 {
                try await c.events.perform {
                    try need(f.owner.validateUserInterfaceItem(command)
                        && NSApp.sendAction(action, to: command.target, from: command), "occurrence-AppKit-menu-dispatch")
                }
                try need(f.text.selectedRanges.map(\.rangeValue) == Array(matches.prefix(count))
                    && f.surface.generation == generation, "occurrence-adds-exact-selected-ranges-without-edit")
            }
            let changes = f.surface.textView(f.text, shouldChangeTextInRanges: matches.prefix(2).map(NSValue.init(range:)),
                replacementStrings: Array(repeating: String(repeating: "x", count: 600_000), count: 2))
            try need(!changes && f.rejections.last == .tooLarge, "occurrence-native-aggregate-budget")
            @MainActor func openReplacement() async throws -> (NSWindow, NSTextView) {
                try await c.events.perform {
                    try need(f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(replace)
                        && NSApp.sendAction(change, to: replace.target, from: replace), "occurrence-replacement-menu-dispatch")
                }
                try await wait("occurrence-replacement-field") { f.native.attachedSheet?.isKeyWindow == true
                    && (f.native.attachedSheet?.firstResponder as? NSTextView)?.isFieldEditor == true }
                guard let sheet = f.native.attachedSheet, let field = sheet.firstResponder as? NSTextView else {
                    throw Failure(stage: "occurrence-replacement-sheet")
                }
                try need(field.string == "gain", "occurrence-replacement-prefills-the-literal")
                return (sheet, field)
            }
            let (cancelled, _) = try await openReplacement()
            try await c.events.perform { f.native.endSheet(cancelled, returnCode: .cancel) }
            try await wait("occurrence-cancel-preserves-selection") {
                f.native.attachedSheet == nil && f.owner.validateUserInterfaceItem(replace)
            }
            try need(same(f.text.string, repeated) && f.edits == 0 && !undo.canUndo
                && f.text.selectedRanges.map(\.rangeValue) == Array(matches.prefix(2)), "occurrence-cancel-is-read-only")
            let (sheet, field) = try await openReplacement()
            try await c.events.perform {
                field.insertText("peak🧭", replacementRange: r(0, field.string.utf16.count))
                sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet))
            }
            try await wait("occurrence-native-replacement-and-undo-group") {
                f.native.attachedSheet == nil && same(f.text.string, "peak🧭 😀 peak🧭 GAIN gain") && undo.groupingLevel == 0
            }
            try need(f.edits == 1 && f.text.selectedRange() == r(0, "peak🧭".utf16.count) && undo.canUndo,
                "complete-replacement-edits-only-the-chosen-occurrences")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, repeated) && !undo.canUndo, "one-native-Undo-restores-the-complete-draft")
            try await c.events.perform { f.text.setSelectedRange(matches[2]) }
            try f.presentCurrentLines()
            try await wait("occurrence-rebuild-after-undo") { f.surface.canSelectNextOccurrence }
            try await c.events.perform {
                try need(NSApp.sendAction(action, to: command.target, from: command), "occurrence-wrap-dispatch")
            }
            try need(f.text.selectedRanges.map(\.rangeValue) == [matches[0], matches[2]], "occurrence-wraps-and-keeps-case")
            try await c.events.perform { f.text.keyDown(with: UIVerification.key("\u{1B}", code: 53, flags: [], window: f.native)) }
            try need(f.text.selectedRanges.map(\.rangeValue) == [matches[0]] && same(f.text.string, repeated),
                "Escape-returns-to-one-selection-without-editing")
        }
        let scopedNames = """
        let amount = 0
        func adjust(amount: Int) {
            let copied = amount
            print("amount", amount) // amount
            let amountMore = 1
            let Amount = 2
            func nested() {
                let amount = 3
                print(amount)
            }
        }
        func neighbor() { print(amount) }
        """
        let scopedSource = scopedNames as NSString
        let signature = scopedSource.range(of: "amount: Int").location
        let copied = scopedSource.range(of: "= amount\n").location + 2
        let printAmount = scopedSource.range(of: ", amount)").location + 2
        let selectedNames = [r(signature, 6), r(copied, 6), r(printAmount, 6)]
        await c.check("native-select-matching-names-in-Swift-scope", value: try value(scopedNames), selection: r(copied + 2)) { f in
            f.owner.update(displayName: "Generated Scope.swift", dirty: false, status: "Ready",
                documentFormat: f.surface.documentFormat, canSave: false, working: false, canReload: false, needsRecovery: false)
            f.owner.selectLanguage(.swift)
            try await f.presentCurrentSyntax(.swift)
            guard let item = UIVerification.menuItem("Edit", "Selection", "Select Matching Names in Scope"), let action = item.action,
                  let next = UIVerification.menuItem("Edit", "Selection", "Select Next Occurrence"),
                  let replace = UIVerification.menuItem("Edit", "Selection", "Replace Selected Occurrences…"), let replacement = replace.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "Scoped name selection menu") }
            @MainActor func choose() throws {
                try need(f.surface.codeNamesInScope() != nil, "The prepared editor has a recognized Swift name and function")
                try need(f.owner.validateUserInterfaceItem(item), "Enable scoped name selection from the native Edit menu")
                try need(NSApp.sendAction(action, to: item.target, from: item), "Dispatch scoped name selection from the native Edit menu")
            }
            let hold = f.hold()
            try await c.events.perform { try choose() }
            try await c.gateEntered(hold)
            try await c.events.perform {
                f.text.setSelectedRange(r(0))
                f.text.setSelectedRange(r(copied + 2))
            }
            await hold.release()
            try await wait("Scoped name selection drains after caret movement") { !f.surface.lineCommands.stateForVerification.hasRetainedWork }
            try need(f.text.selectedRanges.map(\.rangeValue) == [r(copied + 2)] && f.edits == 0,
                "Returning to the original caret does not restore a stale multi-selection")
            try await c.events.perform { try choose() }
            try await wait("Exact scoped selection") { f.text.selectedRanges.map(\.rangeValue) == selectedNames }
            try need(!f.owner.validateUserInterfaceItem(next) && f.owner.validateUserInterfaceItem(replace)
                && f.edits == 0 && !undo.canUndo, "Scope selection excludes comments, text, nested functions and other declarations")
            try await c.events.perform {
                try need(NSApp.sendAction(replacement, to: replace.target, from: replace), "Use the existing grouped replacement sheet")
            }
            try await wait("Scoped name replacement field") { (f.native.attachedSheet?.firstResponder as? NSTextView)?.isFieldEditor == true }
            guard let sheet = f.native.attachedSheet, let field = sheet.firstResponder as? NSTextView else { throw Failure(stage: "Scoped replacement sheet") }
            let changed = NSMutableString(string: scopedNames)
            for range in selectedNames.reversed() { changed.replaceCharacters(in: range, with: "value") }
            try await c.events.perform {
                field.insertText("value", replacementRange: r(0, field.string.utf16.count))
                sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet))
            }
            try await wait("Scoped replacement settles") { f.native.attachedSheet == nil && f.text.string == changed as String && undo.groupingLevel == 0 }
            try need(f.edits == 1 && undo.canUndo, "Scope replacement makes one native edit")
            try await c.events.perform { undo.undo() }
            try need(f.text.string == scopedNames && !undo.canUndo, "One native Undo restores the original Swift draft")
            f.text.setSelectedRange(r(scopedSource.range(of: "// amount").location + 4))
            try await f.presentCurrentSyntax(.swift)
            try need(!f.owner.validateUserInterfaceItem(item), "The command refuses a comment origin")
            let crowded = "func crowded(amount: Int) {\n" + String(repeating: "    print(amount)\n", count: 64) + "}\n"
            f.surface.install(try value(crowded))
            let origin = r((crowded as NSString).range(of: "amount").location + 2)
            f.text.setSelectedRange(origin)
            try await f.presentCurrentSyntax(.swift)
            try await c.events.perform { try choose() }
            try await wait("Over-limit scoped name scan completes") { !f.surface.lineCommands.stateForVerification.hasRetainedWork }
            try need(f.text.selectedRanges.map(\.rangeValue) == [origin] && f.text.string == crowded,
                "An incomplete result never replaces the original selection")
        }
        let scopedPythonSource = #"""
        amount = 0
        class Meter:
            def read(self, amount: int) -> int:
                adjusted = amount + 1
                def nested(amount: int) -> int:
                    return amount
                print("amount", amount) # amount
                return adjusted
            def sibling(self, amount):
                return amount
        """#
        let scopedGoSource = #"""
        package sample
        var amount = 0
        func read(amount int) int {
            adjusted := amount + 1
            println("amount", amount) // amount
            return adjusted
        }
        func sibling(amount int) int { return amount }
        """#
        await c.check("native-select-matching-names-in-Python-and-Go", value: try value(scopedPythonSource), selection: r(0)) { f in
            let examples = [(scopedPythonSource, TextSyntaxLanguage.python, "Generated Scope.py"),
                            (scopedGoSource, .go, "Generated Scope.go")]
            for (contents, language, filename) in examples {
                f.surface.install(try value(contents))
                f.owner.update(displayName: filename, dirty: false, status: "Ready", documentFormat: f.surface.documentFormat,
                    canSave: false, working: false, canReload: false, needsRecovery: false)
                f.owner.selectLanguage(language)
                let source = contents as NSString
                let signature = source.range(of: language == .python ? "amount: int" : "amount int").location
                let use = source.range(of: "amount + 1").location
                let printArgument = source.range(of: ", amount)").location + 2
                f.text.setSelectedRange(r(use + 2))
                try await f.presentCurrentSyntax(language)
                guard let item = UIVerification.menuItem("Edit", "Selection", "Select Matching Names in Scope"),
                      let action = item.action else { throw Failure(stage: "Missing scoped selection menu") }
                try await c.events.perform {
                    try need(f.owner.validateUserInterfaceItem(item) && NSApp.sendAction(action, to: item.target, from: item),
                             "Dispatch scoped selection from the native Edit menu")
                }
                try await wait("Select only the checked names in the current function") {
                    f.text.selectedRanges.map(\.rangeValue) == [r(signature, 6), r(use, 6), r(printArgument, 6)]
                }
                try need(f.text.string == contents && f.edits == 0, "Scoped selection excluded literals and made no edit")
            }
        }
        let scopedScript = #"""
        const amount = 0;
        function read(amount) {
            const adjusted = amount + 1;
            const expression = /amount/;
            function nested(amount) { return amount; }
            console.log("amount", `amount`, amount); // amount
            return adjusted;
        }
        function sibling(amount) { return amount; }
        """#
        await c.check("native-select-matching-names-in-JavaScript-and-TypeScript", value: try value(scopedScript), selection: r(0)) { f in
            let typed = scopedScript.replacingOccurrences(of: "function read(amount)", with: "function read(amount: number): number")
            let examples = [(scopedScript, TextSyntaxLanguage.javascript, "Generated Scope.js"),
                            (typed, .typescript, "Generated Scope.ts")]
            for (contents, language, filename) in examples {
                f.surface.install(try value(contents))
                f.owner.update(displayName: filename, dirty: false, status: "Ready", documentFormat: f.surface.documentFormat,
                    canSave: false, working: false, canReload: false, needsRecovery: false)
                f.owner.selectLanguage(language)
                let source = contents as NSString
                let signature = source.range(of: "function read(").location + "function read(".utf16.count
                let use = source.range(of: "amount + 1").location
                let logArgument = source.range(of: ", amount)").location + 2
                f.text.setSelectedRange(r(use + 2))
                try await f.presentCurrentSyntax(language)
                try need(f.surface.currentOutlineForSymbols?.opaqueScriptTokens?.contains(where: {
                    $0.range == source.range(of: "/amount/") && $0.kind == .string
                }) == true, "Use the checked regex token in the visible script outline")
                try need(f.surface.currentOutlineForSymbols?.value.scope(containing: r(use, 6))?.entry.title == "read",
                    "The origin belongs to the checked script function")
                try need(f.surface.codeNamesInScope() != nil, "Prepare the checked script names at the caret")
                guard let item = UIVerification.menuItem("Edit", "Selection", "Select Matching Names in Scope"),
                      let action = item.action else { throw Failure(stage: "Missing script scoped selection menu") }
                try await c.events.perform {
                    try need(f.owner.validateUserInterfaceItem(item) && NSApp.sendAction(action, to: item.target, from: item),
                        "Dispatch script scoped selection from the native Edit menu")
                }
                try await wait("Select the checked script names in the current function") {
                    f.text.selectedRanges.map(\.rangeValue) == [r(signature, 6), r(use, 6), r(logArgument, 6)]
                }
                try need(f.text.string == contents && f.edits == 0, "Select ignored regex, strings, comments and nested declarations")
                f.text.setSelectedRange(r(source.range(of: "/amount/").location + 3))
                try need(!f.owner.validateUserInterfaceItem(item), "A regex literal cannot start scoped selection")
                let ambiguous = contents.replacingOccurrences(of: "`amount`", with: "`${amount}`")
                f.surface.install(try value(ambiguous))
                f.text.setSelectedRange(r(use + 2))
                try await f.presentCurrentSyntax(language)
                try need(!f.owner.validateUserInterfaceItem(item), "Ambiguous script structure does not offer scoped selection")
            }
        }
        let scopedC = #"""
        static int read(int amount) {
            int adjusted = amount + 1;
            int table[2] = {1, 2};
            consume("amount", amount); // amount
            return table[0] + adjusted;
        }
        static int sibling(int amount) { return amount; }
        """#
        await c.check("native-select-matching-names-in-C-and-Cpp", value: try value(scopedC), selection: r(0)) { f in
            let cpp = scopedC.replacingOccurrences(of: #""amount""#, with: #"R"tag(amount)tag""#)
            for (contents, language, filename) in [(scopedC, TextSyntaxLanguage.c, "Generated Scope.c"), (cpp, .cpp, "Generated Scope.cpp")] {
                f.surface.install(try value(contents))
                f.owner.update(displayName: filename, dirty: false, status: "Ready", documentFormat: f.surface.documentFormat,
                    canSave: false, working: false, canReload: false, needsRecovery: false)
                f.owner.selectLanguage(language)
                let source = contents as NSString
                let signature = source.range(of: "int amount").location + 4
                let use = source.range(of: "amount + 1").location
                let argument = source.range(of: ", amount)").location + 2
                f.text.setSelectedRange(r(use + 2))
                try await f.presentCurrentSyntax(language)
                guard let item = UIVerification.menuItem("Edit", "Selection", "Select Matching Names in Scope"),
                      let action = item.action else { throw Failure(stage: "Missing scoped C name selection menu") }
                try await c.events.perform {
                    try need(f.owner.validateUserInterfaceItem(item) && NSApp.sendAction(action, to: item.target, from: item),
                        "Dispatch scoped selection from the recognized C-family function")
                }
                try await wait("Select only exact code names in the current C-family function") {
                    f.text.selectedRanges.map(\.rangeValue) == [r(signature, 6), r(use, 6), r(argument, 6)]
                }
                try need(f.text.string == contents && f.edits == 0, "Exclude literals, comments and the sibling function")
                let guarded = "#if GENERATED\n" + contents + "\n#endif\n"
                f.surface.install(try value(guarded))
                f.text.setSelectedRange(r((guarded as NSString).range(of: "amount + 1").location + 2))
                try await f.presentCurrentSyntax(language)
                try need(!f.owner.validateUserInterfaceItem(item), "Withhold selection inside a preprocessor branch")
                if language == .cpp {
                    let lambda = contents.replacingOccurrences(of: "return table[0] + adjusted;",
                        with: "auto another = [amount] /* capture */ () { return amount; };\n    return another();")
                    f.surface.install(try value(lambda))
                    f.text.setSelectedRange(r(use + 2))
                    try await f.presentCurrentSyntax(language)
                    try need(!f.owner.validateUserInterfaceItem(item), "Withhold selection when a nested lambda is present")
                }
            }
        }
        let lastEditText = "Header\n🧭 let value = 3\nFooter\n"
        let lastEditValue = try value(lastEditText)
        let editOffset = (lastEditText as NSString).range(of: "3").location
        await c.check("go-to-last-native-edit", value: lastEditValue, selection: r(0)) { f in
            guard let last = UIVerification.menuItem("Go", "Go to Last Edit"), let jump = last.action,
                  let previous = f.owner.discoverableCommands().first(where: { $0.0.title == "Previous Text Location" })?.0,
                  let back = previous.action else { throw Failure(stage: "last-edit-native-commands") }
            try await c.events.perform {
                try need(!f.owner.validateUserInterfaceItem(last), "last-edit-disabled-on-initial-load")
                f.text.insertText("42", replacementRange: r(editOffset, 1))
                f.text.breakUndoCoalescing()
                try f.presentCurrentLines()
                let origin = r(f.text.string.utf16.count)
                f.text.setSelectedRange(origin)
                try need(f.owner.validateUserInterfaceItem(last) && NSApp.sendAction(jump, to: f.owner, from: last)
                    && f.text.selectedRange() == r(editOffset), "last-edit-exact-native-offset-after-replacement")
                try need(f.owner.validateUserInterfaceItem(previous) && NSApp.sendAction(back, to: f.owner, from: previous)
                    && f.text.selectedRange() == origin && f.edits == 1, "last-edit-uses-existing-navigation-history")
                try need(f.text.undoManager?.canUndo == true, "last-edit-keeps-native-undo")
                f.text.undoManager?.undo()
                try f.presentCurrentLines()
                f.text.setSelectedRange(r(0))
                try need(same(f.text.string, lastEditText) && f.owner.validateUserInterfaceItem(last)
                    && NSApp.sendAction(jump, to: f.owner, from: last) && f.text.selectedRange() == r(editOffset),
                    "last-edit-follows-native-undo-without-changing-text")
                f.surface.install(lastEditValue)
                try need(!f.owner.validateUserInterfaceItem(last), "last-edit-cleared-on-reload")
            }
        }
        let bookmarkSource = "A\n🧭 First landmark\nMiddle\nSecond landmark\nEnd\n"
        let bookmarkValue = try value(bookmarkSource)
        await c.check("line-bookmarks-follow-native-edits", value: bookmarkValue, selection: r(2)) { f in
            guard let bookmarks = UIVerification.menuItem("Go", "Line Bookmarks")?.submenu,
                  let toggle = bookmarks.item(withTitle: "Toggle Line Bookmark"),
                  let show = bookmarks.item(withTitle: "Choose Line Bookmark…") else { throw Failure(stage: "bookmark-native-menu") }
            @MainActor func send(_ command: NSMenuItem) throws {
                guard let action = command.action, f.owner.validateUserInterfaceItem(command),
                      NSApp.sendAction(action, to: f.owner, from: command) else { throw Failure(stage: "bookmark-native-action") }
            }
            try await c.events.perform {
                try need(!f.owner.validateUserInterfaceItem(show), "new-editor-has-no-bookmarks")
                try send(toggle)
                guard let second = f.surface.lineIndex?.start(ofLine: 4) else { throw Failure(stage: "bookmark-generated-line") }
                f.text.setSelectedRange(r(second))
                try send(toggle)
                try need(f.surface.bookmarkedLines == [2, 4] && f.edits == 0, "bookmark-markers-do-not-edit-the-text")
                f.text.insertText("Header above\nAdded Context\n", replacementRange: r(0))
                f.text.breakUndoCoalescing()
                try f.presentCurrentLines()
                f.facts["shiftedBookmarkLines"] = f.surface.bookmarkedLines
                try need(f.surface.bookmarkedLines == [4, 6], "bookmark-points-follow-prefix-with-two-new-lines")
                f.text.setSelectedRange(r(0))
                let key = String(UnicodeScalar(NSF2FunctionKey)!)
                try need(NSApp.mainMenu?.performKeyEquivalent(with: UIVerification.key(key, code: 120, flags: [], window: f.native)) == true
                    && f.text.selectedRange().location == f.surface.lineIndex?.start(ofLine: 4), "bookmark-next-native-F2")
                try send(show)
            }
            try await wait("visible-line-bookmark-picker") { f.native.attachedSheet?.isKeyWindow == true }
            guard let sheet = f.native.attachedSheet else { throw Failure(stage: "bookmark-picker-missing") }
            let before = f.text.selectedRange()
            try await c.events.perform { sheet.sendEvent(UIVerification.key("\u{1b}", code: 53, flags: [], window: sheet)) }
            try await wait("line-bookmark-picker-cancelled") { f.native.attachedSheet == nil && f.owner.validateUserInterfaceItem(show) }
            try need(f.text.selectedRange() == before, "bookmark-cancel-keeps-caret")
            try await c.events.perform { try send(show) }
            try await wait("line-bookmark-picker-reopened") { f.native.attachedSheet?.isKeyWindow == true }
            guard let reopened = f.native.attachedSheet else { throw Failure(stage: "bookmark-reopened-picker-missing") }
            if let output = c.evidenceDirectory {
                try await UIVerification.snapshot(reopened, to: output.appendingPathComponent("editor-line-bookmark-picker.png"))
            }
            try await c.events.perform {
                reopened.sendEvent(UIVerification.key("\u{f701}", code: 125, flags: [], window: reopened))
                reopened.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: reopened))
            }
            try await wait("line-bookmark-selected-from-picker") {
                f.native.attachedSheet == nil && f.text.selectedRange().location == f.surface.lineIndex?.start(ofLine: 6)
            }
            try await c.events.perform {
                f.text.undoManager?.undo()
                try f.presentCurrentLines()
                try need(same(f.text.string, bookmarkSource) && f.surface.bookmarkedLines == [2, 4], "bookmark-points-follow-native-undo")
                f.text.setSelectedRange(r(2))
                try send(toggle)
                try need(f.surface.bookmarkedLines == [4], "bookmark-toggle-removes-the-one-mark")
                f.text.insertText("Replacement document\n", replacementRange: r(0, f.text.string.utf16.count))
                try f.presentCurrentLines()
                try need(f.surface.bookmarkedLines.isEmpty, "bookmark-full-replacement-clears-unbound-lines")
                f.text.setSelectedRange(r(0))
                try send(toggle)
                f.surface.install(bookmarkValue)
                try need(!f.owner.validateUserInterfaceItem(show) && f.surface.bookmarkedLines.isEmpty, "bookmark-cleared-on-reload")
            }
        }
        let completionSource = "func reportValue() {}\nre"
        await c.check("inline-local-name-uses-native-Tab-and-Undo", value: try value(completionSource),
                      selection: r(completionSource.utf16.count)) { f in
            f.owner.selectLanguage(.swift)
            let p = UIVerification.key("p", code: 35, flags: [], window: f.native)
            let escape = UIVerification.key("\u{1b}", code: 53, flags: [], window: f.native)
            let tab = UIVerification.key("\t", code: 48, flags: [], window: f.native)
            try await c.events.perform { f.native.sendEvent(p) }
            try await f.presentCurrentSyntax(.swift)
            try need(f.text.string == completionSource + "p" && f.text.inlineName == nil,
                "inline-completion-is-off-by-default")
            var preferences = EditorPreferences()
            preferences.showsInlineNames = true
            f.surface.applyEditorPreferences(preferences, pointSize: 15)

            @MainActor func doTypePrefix() async throws {
                try await c.events.perform {
                    f.text.undoManager?.undo()
                    try need(f.text.string == completionSource, "inline-completion-starts-from-the-exact-draft")
                    f.text.setSelectedRange(r(completionSource.utf16.count))
                    f.native.sendEvent(p)
                }
                try await f.presentCurrentSyntax(.swift)
                try need(f.text.inlineName?.suffix == "ortValue" && f.text.hasVisibleInlineName
                    && f.text.string == completionSource + "p", "inline-completion-is-a-visible-preview")
            }
            try await doTypePrefix()
            if let output = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: output.appendingPathComponent("editor-inline-name.png"))
            }
            try await c.events.perform { f.native.sendEvent(escape) }
            try need(f.text.inlineName == nil && f.text.string == completionSource + "p", "Escape-dismisses-without-editing")
            try await doTypePrefix()
            try await c.events.perform {
                f.native.sendEvent(tab)
                try need(f.text.inlineName == nil && f.text.string == "func reportValue() {}\nreportValue",
                    "Tab-accepts-only-the-previewed-name")
                f.text.undoManager?.undo()
                try need(f.text.string == completionSource + "p", "inline-name-insertion-has-one-native-Undo")
            }
            try await doTypePrefix()
            try await c.events.perform {
                f.text.setMarkedText("入力", selectedRange: r(2), replacementRange: f.text.selectedRange())
                try need(f.text.hasMarkedText() && f.text.inlineName == nil,
                    "native-composition-clears-the-suggestion")
                f.text.unmarkText()
            }
            let ambiguous = "func reportValue() {}\nfunc reportTotal() {}\nre"
            f.surface.install(try value(ambiguous))
            try await c.events.perform {
                f.text.setSelectedRange(r(ambiguous.utf16.count))
                f.native.sendEvent(p)
            }
            try await f.presentCurrentSyntax(.swift)
            try need(f.text.inlineName == nil && f.text.string == ambiguous + "p", "ambiguous-prefix-still-belongs-to-native-typing")
        }
        let pythonMember = """
            def reportGlobal():
                return 1

            class Layer:
                def reportValue(self):
                    return 2

                def draw(self):
                    self.re
            """
        await c.check("inline-python-member-name-stays-in-its-class", value: try value(pythonMember),
                      selection: r(pythonMember.utf16.count)) { f in
            f.owner.selectLanguage(.python)
            var preferences = EditorPreferences()
            preferences.showsInlineNames = true
            f.surface.applyEditorPreferences(preferences, pointSize: 15)
            let p = UIVerification.key("p", code: 35, flags: [], window: f.native)
            let tab = UIVerification.key("\t", code: 48, flags: [], window: f.native)
            try await c.events.perform { f.native.sendEvent(p) }
            try await f.presentCurrentSyntax(.python)
            try need(f.text.inlineName?.suffix == "ortValue" && f.text.string == pythonMember + "p",
                "inline-python-name-comes-from-the-bound-receiver")
            try await c.events.perform {
                f.native.sendEvent(tab)
                try need(f.text.string == String(pythonMember.dropLast(2)) + "reportValue", "Tab-inserts-the-matching-method")
                f.text.undoManager?.undo()
                try need(f.text.string == pythonMember + "p", "Python-member-insertion-has-one-Undo")
            }
        }
        let swiftMember = """
            func reportGlobal() {}
            struct Report {
                static func reportSnapshot() {}
                func reportValue() {}
                func draw() {
                    self.re
                }
            }
            """
        let partial = (swiftMember as NSString).range(of: "self.re")
        let caret = NSMaxRange(partial)
        let typedSwift = (swiftMember as NSString).replacingCharacters(in: r(caret), with: "p")
        let fullSwift = (swiftMember as NSString).replacingCharacters(in: r(caret - 2, 2), with: "reportValue")
        await c.check("inline-swift-self-name-stays-in-its-type", value: try value(swiftMember), selection: r(caret)) { f in
            f.owner.selectLanguage(.swift)
            var preferences = EditorPreferences()
            preferences.showsInlineNames = true
            f.surface.applyEditorPreferences(preferences, pointSize: 15)
            let p = UIVerification.key("p", code: 35, flags: [], window: f.native)
            let tab = UIVerification.key("\t", code: 48, flags: [], window: f.native)
            try await c.events.perform { f.native.sendEvent(p) }
            try await f.presentCurrentSyntax(.swift)
            try need(f.text.inlineName?.suffix == "ortValue" && f.text.hasVisibleInlineName && f.text.string == typedSwift,
                "Swift self suggests the local instance member")
            try await c.events.perform { f.native.sendEvent(tab) }
            try need(f.text.string == fullSwift, "Tab inserts only the method name")
            try await f.presentCurrentSyntax(.swift)
            try need(f.surface.matchingDeclarations().map(\.entry.title) == ["reportValue"],
                "Find Declaration resolves the inserted instance member")
            try await c.events.perform { f.text.undoManager?.undo() }
            try need(f.text.string == typedSwift, "Swift self completion has a single Undo")
        }
        let occurrenceSource = "let café = caféCount\nlet Café = café\n"
        let occurrenceValue = try value(occurrenceSource)
        await c.check("replace-occurrences-seeds-native-review", value: occurrenceValue, selection: r(4, 4)) { f in
            guard let item = UIVerification.menuItem("Edit", "Replacements", "Replace Occurrences in File…"), let action = item.action else {
                throw Failure(stage: "replace-occurrences-native-command")
            }
            let find = f.surface.find
            try await c.events.perform {
                find.findInSelection()
                find.bar.replacement.stringValue = "Previous replacement"
                f.text.setSelectedRange(r(6))
                try need(f.native.makeFirstResponder(f.text), "replace-occurrences-in-editor")
                try need(f.owner.validateUserInterfaceItem(item) && NSApp.sendAction(action, to: f.owner, from: item),
                    "replace-occurrences-from-caret")
                try need(find.bar.query.stringValue == "café" && find.bar.replacement.stringValue.isEmpty
                    && find.currentOptions.matchesCase && find.currentOptions.matchMode == .wholeWord
                    && find.bar.replacement.currentEditor() === f.native.firstResponder
                    && f.text.selectedRange() == r(6) && f.edits == 0, "replace-occurrences-prefills-native-review-without-an-edit")
            }
            try await wait("replace-occurrences-ready") { find.matchCount == 2 && find.bar.replaceAll.isEnabled }
            try await c.events.perform {
                for character in "old" {
                    f.native.sendEvent(UIVerification.key(String(character), code: 0, flags: [], window: f.native))
                }
                try need(find.bar.replacement.stringValue == "old", "replace-occurrences-native-initial-replacement")
                guard let field = find.bar.replacement.currentEditor() as? NSTextView else {
                    throw Failure(stage: "replace-occurrences-native-field-editor")
                }
                find.perform(.replaceAll)
                field.insertText("value", replacementRange: r(0, field.string.utf16.count))
                try need(find.isWorking && find.bar.replacement.stringValue == "value",
                    "replace-occurrences-native-typing-while-old-replacement-pends")
            }
            try await c.drain(f)
            try need(same(f.text.string, occurrenceSource) && f.edits == 0 && f.text.undoManager?.canUndo != true
                && find.bar.notice.stringValue == "Replacement text changed" && find.bar.replaceAll.isEnabled,
                "replace-occurrences-refuses-old-replacement-text")
            try await c.events.perform { find.bar.replaceAll.performClick(nil) }
            try await c.drain(f)
            try need(same(f.text.string, "let value = caféCount\nlet Café = value\n") && f.edits == 1,
                "replace-occurrences-whole-case-matches-only")
            try await c.events.perform {
                f.text.undoManager?.undo()
                try need(same(f.text.string, occurrenceSource) && f.edits == 2,
                    "replace-occurrences-one-native-undo")
                f.text.setSelectedRange(r(0, 8))
                try need(f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(item)
                    && NSApp.sendAction(action, to: f.owner, from: item), "replace-occurrences-from-selection")
                try need(find.bar.query.stringValue == "let café" && find.currentOptions.matchMode == .contains,
                    "replace-occurrences-literal-selection")
            }
        }
        await c.check("single-find-replacement-preserves-other-lines", value: occurrenceValue, selection: r(0)) { f in
            guard let bookmark = UIVerification.menuItem("Go", "Line Bookmarks")?.submenu?.item(withTitle: "Toggle Line Bookmark"),
                  let toggle = bookmark.action else { throw Failure(stage: "find-replacement-bookmark-command") }
            let find = f.surface.find
            let line = (occurrenceSource as NSString).range(of: "let Café")
            try await c.events.perform {
                f.text.setSelectedRange(r(line.location))
                try need(f.owner.validateUserInterfaceItem(bookmark) && NSApp.sendAction(toggle, to: f.owner, from: bookmark),
                    "find-replacement-mark-second-line")
                f.text.setSelectedRange(r(4, 4))
                find.bar.query.stringValue = "café"
                find.bar.replacement.stringValue = "longName"
                find.perform(.showReplaceInterface)
            }
            try await wait("single-find-replacement-ready") { find.matchCount > 0 && find.bar.replace.isEnabled }
            try await c.events.perform { find.bar.replace.performClick(nil) }
            try await c.drain(f)
            try f.presentCurrentLines()
            try need(same(f.text.string, "let longName = caféCount\nlet Café = café\n") && f.edits == 1
                && f.proxy.admissions == [["location": 4, "length": 4, "replacementUTF16": 8]]
                && f.surface.bookmarkedLines == [2], "find-replace-admits-only-the-match-and-retains-bookmark")
            try await c.events.perform {
                f.text.undoManager?.undo()
                try f.presentCurrentLines()
                try need(same(f.text.string, occurrenceSource) && f.surface.bookmarkedLines == [2] && f.edits == 2,
                    "localized-replacement-undo-preserves-other-line-mark")
            }
        }
        let scopeText = """
        func outer() {
            let token = 0
            func
            inner() {
                let token = 1
            }
            let token = 2
        }
        """ + "\n"
        let innerLine = (scopeText as NSString).range(of: "let token = 1").location
        await c.check("find-in-current-outline-scope", value: try value(scopeText), selection: r(innerLine)) { f in
            f.owner.selectLanguage(.swift)
            let generation = f.surface.generation
            let input = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: generation, text: scopeText,
                format: f.surface.documentFormat, language: .swift)
            let prepared = await Task.detached { EditorPreparationOwner.prepare(input, .init()) }.value
            guard case .presentation(let presentation) = prepared,
                  f.surface.present(presentation, for: generation),
                  let command = UIVerification.menuItem("Edit", "Search Scope", "Find in Current Scope…"), let action = command.action else {
                throw Failure(stage: "find-outline-native-presentation")
            }
            let find = f.surface.find
            try await c.events.perform {
                f.native.setContentSize(f.native.contentMinSize)
                find.applyInterfaceScale(1.5)
                find.bar.query.stringValue = "token"
                try need(f.surface.currentSearchScope?.name == "inner" && f.owner.validateUserInterfaceItem(command)
                    && NSApp.sendAction(action, to: f.owner, from: command), "find-outline-selects-innermost-scope")
                try need(f.text.selectedRange() == r(innerLine) && find.bar.query.placeholderString == "Find in inner"
                    && find.bar.options.item(at: 0)?.title == "In inner"
                    && find.bar.options.toolTip == "Search only in inner", "find-outline-scope-visible-without-moving-editor-caret")
            }
            try await wait("find-outline-one-match") { find.matchCount == 1 && !find.isWorking }
            if let output = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: output.appendingPathComponent("editor-find-current-scope.png"))
            }
            try await c.events.perform {
                find.perform(.showReplaceInterface)
                find.bar.replacement.stringValue = "value"
                try need(find.bar.replaceAll.isEnabled, "find-outline-replace-ready")
                find.bar.replaceAll.performClick(nil)
            }
            try await c.drain(f)
            let expected = scopeText.replacingOccurrences(of: "let token = 1", with: "let value = 1")
            try need(same(f.text.string, expected) && f.edits == 1 && find.matchCount == 0 && !find.bar.replaceAll.isEnabled
                && find.bar.count.stringValue == "Scope changed", "find-outline-replaces-only-inside-and-expires")
            guard let document = find.bar.options.menu?.item(withTitle: "Search Whole Document"), let rescope = document.action else {
                throw Failure(stage: "find-outline-document-option")
            }
            try await c.events.perform {
                try need(NSApp.sendAction(rescope, to: document.target, from: document), "find-outline-explicit-document-scope")
            }
            try await wait("find-outline-whole-document-restored") { find.matchCount == 2 && !find.isWorking }
            try await c.events.perform {
                f.text.undoManager?.undo()
                try need(same(f.text.string, scopeText) && f.edits == 2, "find-outline-one-native-undo")
            }
        }
        let brackets = "let value = ({[\"😀}\": 1] /* ) ] } */ })\n"
        let source = brackets as NSString
        let openBrace = source.range(of: "{[").location
        let closeBrace = source.range(of: "})\n").location
        let closeSquare = source.range(of: "] /*").location
        await c.check("native-bracket-navigation-ignores-strings-and-comments", value: try value(brackets), selection: r(openBrace)) { f in
            f.owner.selectLanguage(.swift)
            @MainActor func command(_ title: String) throws {
                guard let item = f.owner.discoverableCommands().first(where: { $0.0.title == title })?.0,
                      let action = item.action, f.owner.validateUserInterfaceItem(item) else { throw Failure(stage: "bracket-native-menu") }
                try need(NSApp.sendAction(action, to: item.target, from: item), "bracket-native-menu-dispatch")
            }
            let generation = f.surface.generation
            try await c.events.perform {
                let key = UIVerification.key("\\", code: 42, flags: [.command, .shift], window: f.native)
                try need(NSApp.mainMenu?.performKeyEquivalent(with: key) == true, "matching-bracket-native-key-equivalent")
            }
            try await c.drain(f)
            try need(f.text.selectedRange() == r(closeBrace), "bracket-skips-quoted-and-comment-braces")
            try await c.events.perform { try command("Previous Text Location") }
            try need(f.text.selectedRange() == r(openBrace), "bracket-jump-previous-restores-original-caret")
            try await c.events.perform { try command("Next Text Location") }
            try need(f.text.selectedRange() == r(closeBrace), "bracket-jump-next-restores-matching-caret")
            try await c.events.perform { f.text.isEditable = false; try command("Go to Matching Bracket") }; try await c.drain(f)
            try need(f.text.selectedRange() == r(openBrace), "bracket-navigation-works-in-read-only-text")
            try await c.events.perform {
                f.text.setSelectedRange(r(source.range(of: "😀").location))
                try command("Select Inside Brackets")
            }
            try await c.drain(f)
            try need(f.text.selectedRange() == r(openBrace + 2, closeSquare - openBrace - 2), "bracket-selects-innermost-body")
            try await c.events.perform { try command("Select Inside Brackets") }; try await c.drain(f)
            try need(f.text.selectedRange() == r(openBrace + 1, closeBrace - openBrace - 1), "bracket-selection-expands-to-parent")
            let input = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: generation, text: brackets,
                format: f.surface.documentFormat, language: .swift)
            let prepared = await Task.detached { EditorPreparationOwner.prepare(input, .init()) }.value
            guard case .presentation(let style) = prepared, f.surface.present(style, for: generation) else {
                throw Failure(stage: "expand-selection-current-syntax")
            }
            let string = source.range(of: "\"😀}\"")
            try await c.events.perform {
                f.text.setSelectedRange(string)
                let key = UIVerification.key("\u{f703}", code: 124, flags: [.command, .control, .shift], window: f.native)
                try need(NSApp.mainMenu?.performKeyEquivalent(with: key) == true, "expand-selection-uses-native-shortcut")
            }
            try await c.drain(f)
            let inside = r(openBrace + 2, closeSquare - openBrace - 2)
            try need(f.text.selectedRange() == inside, "expand-selection-inner-brackets-in-read-only-editor")
            let viewport = f.surface.scrollView.contentView.bounds.origin
            try await c.events.perform { try command("Expand Selection") }; try await c.drain(f)
            try need(f.text.selectedRange() == r(openBrace + 1, closeSquare - openBrace), "expand-selection-includes-brackets")
            try await c.events.perform { try command("Shrink Selection") }
            try need(f.text.selectedRange() == inside && f.surface.scrollView.contentView.bounds.origin == viewport,
                "shrink-selection-restores-prior-range-and-viewport")
            try await c.events.perform { f.owner.findEditorCommand(nil) }
            try await wait("shrink-selection-command-finder-is-key") { f.owner.commandFinder.window?.isKeyWindow == true }
            try await c.events.perform {
                f.owner.commandFinder.query.stringValue = "shrink selection"
                f.owner.commandFinder.updateMatches()
                try need(f.owner.commandFinder.matches.count == 1, "shrink-selection-discoverable")
                f.facts["shrink-listed-enabled"] = f.owner.commandFinder.matches.first?.enabled == true
                f.owner.commandFinder.activateSelection(nil)
                f.facts["shrink-immediate-key"] = f.native.isKeyWindow
                f.facts["shrink-immediate-focus"] = f.native.firstResponder === f.text
            }
            do { try await wait("shrink-selection-from-command-finder") { f.native.isKeyWindow && f.text.selectedRange() == string } }
            catch {
                f.facts["shrink-retained-trail"] = f.surface.lineCommands.canAdjustSelection(.shrink)
                f.facts["shrink-panel-remaining"] = f.owner.commandFinder.window != nil
                throw error
            }
            try need(f.text.selectedRange() == string && !f.surface.lineCommands.canAdjustSelection(.shrink),
                "shrink-selection-restores-original-literal")
            try await c.events.perform { try command("Expand Selection") }; try await c.drain(f)
            try await c.events.perform { f.text.setSelectedRange(r(2)) }
            try need(!f.surface.lineCommands.canAdjustSelection(.shrink), "a-new-selection-retires-the-expansion-trail")
            let gate = f.hold()
            try await c.events.perform { f.text.setSelectedRange(r(openBrace)); try command("Go to Matching Bracket") }
            try await c.gateEntered(gate)
            try await c.events.perform { f.text.setSelectedRange(r(1)) }
            await gate.release(); try await c.drain(f)
            try need(f.text.selectedRange() == r(1) && f.surface.generation == generation && f.edits == 0
                && f.proxy.calls == 0 && same(f.text.string, brackets) && f.text.undoManager?.canUndo == false,
                "stale-navigation-keeps-caret-text-and-Undo")
            let match = EditorLineCommand.navigateBrackets(.matching, .jsonc)
            try need(EditorLineCommands.plan(match, text: "[/* ] */1]", selection: r(0), maximumBytes: 64) == .select(r(9))
                && EditorLineCommands.plan(match, text: "([)]", selection: r(0), maximumBytes: 64) == .refused(.noMatchingBracket),
                "JSONC-bracket-lexing-and-mismatched-refusal")
            let rust = "fn sample<'a>() { let raw = r#\"}\"#; let ch = '}'; /* {} */ }"
            let rustOpen = (rust as NSString).range(of: "{").location
            try need(EditorLineCommands.plan(.navigateBrackets(.matching, .rust), text: rust,
                selection: r(rustOpen), maximumBytes: 128) == .select(r(rust.utf16.count - 1)),
                "Rust-bracket-skips-raw-and-character-literals-and-comments")
        }
        let surroundOriginal = "keep 😀e\u{301}\nsecond\ntail"
        let surrounded = "😀e\u{301}\nsecond"
        let surroundRange = (surroundOriginal as NSString).range(of: surrounded)
        await c.check("native-surround-selection-all-pairs-Unicode-Undo-and-admission", value: try value(surroundOriginal),
                      selection: surroundRange) { f in
            guard let undo = f.text.undoManager else { throw Failure(stage: "surround-native-Undo") }
            try await c.events.perform { f.owner.findEditorCommand(nil) }
            try await wait("surround-command-finder-is-key") { f.owner.commandFinder.window?.isKeyWindow == true }
            try await c.events.perform {
                f.owner.commandFinder.query.stringValue = "surround parentheses"
                f.owner.commandFinder.updateMatches()
                try need(f.owner.commandFinder.matches.count == 1, "nested-category-command-search")
                f.owner.commandFinder.activateSelection(nil)
            }
            try await c.drain(f)
            try need(same(f.text.string, (surroundOriginal as NSString).replacingCharacters(in: surroundRange,
                with: "(" + surrounded + ")")), "command-finder-dispatches-real-surround-menu")
            try await c.events.perform { undo.undo(); f.text.setSelectedRange(surroundRange) }; try await c.drain(f)
            for pair in EditorSurroundingPair.allCases {
                let item = try f.surroundItem(pair)
                try need(f.owner.validateUserInterfaceItem(item), "selected-surround-command-is-enabled")
                try await c.events.perform { try need(NSApp.sendAction(item.action!, to: item.target, from: item), "native-surround-dispatch") }
                try await c.drain(f)
                let expected = (surroundOriginal as NSString).replacingCharacters(in: surroundRange,
                    with: pair.open + surrounded + pair.close)
                try need(same(f.text.string, expected) && f.text.selectedRange() == r(surroundRange.location + 1, surroundRange.length)
                    && undo.undoActionName == "Surround Selection", "surround-keeps-selected-exact-Unicode-and-line-endings")
                try await c.events.perform { undo.undo() }; try await c.drain(f)
                try need(same(f.text.string, surroundOriginal) && !undo.canUndo, "surround-is-one-native-Undo")
                try await c.events.perform { f.text.setSelectedRange(surroundRange) }
            }
            let item = try f.surroundItem(.braces)
            try await c.events.perform { f.text.isEditable = false }
            try need(!f.owner.validateUserInterfaceItem(item), "readonly-surround-command-disabled")
            try await c.events.perform { _ = NSApp.sendAction(item.action!, to: item.target, from: item); f.text.isEditable = true; f.text.setSelectedRange(r(0)) }
            try need(!f.owner.validateUserInterfaceItem(item), "empty-selection-surround-disabled")
            try await c.events.perform { _ = NSApp.sendAction(item.action!, to: item.target, from: item) }
            try await c.drain(f)
            try need(same(f.text.string, surroundOriginal) && !undo.canUndo, "readonly-and-empty-selection-do-not-mutate")
            try need(EditorLineCommands.plan(.surroundSelection(.doubleQuotes), text: "😀", selection: r(1, 1), maximumBytes: 16)
                == .refused(.invalidSelection), "surround-refuses-split-surrogate")
            try need(EditorLineCommands.plan(.surroundSelection(.braces), text: "data", selection: r(0, 4), maximumBytes: 5)
                == .refused(.tooLarge), "surround-refuses-growth-beyond-byte-bound")
        }
        let inlineCode = " `e\u{301}` "
        let inlineOriginal = "Use 🧭 " + inlineCode + " here.\nKeep this line."
        let inlineRange = (inlineOriginal as NSString).range(of: inlineCode)
        let inlineFormat = TextDocumentFormat(bom: false, lineEnding: .crlf)
        await c.check("native-Markdown-inline-code-keeps-exact-selection-and-Undo",
                      value: try .edited(inlineOriginal, format: inlineFormat), selection: inlineRange) { f in
            f.owner.selectLanguage(.markdown)
            guard let item = UIVerification.menuItem("Edit", "Surround Selection", "Markdown Inline Code"),
                  let action = item.action, let undo = f.text.undoManager else {
                throw Failure(stage: "Markdown Inline Code menu is missing")
            }
            try need(f.owner.validateUserInterfaceItem(item), "Markdown Inline Code is enabled for the selected draft")
            try await c.events.perform { try need(NSApp.sendAction(action, to: item.target, from: item), "Markdown Inline Code dispatch") }
            try await c.drain(f)
            let expected = (inlineOriginal as NSString).replacingCharacters(in: inlineRange,
                with: "`` " + inlineCode + " ``")
            try need(same(f.text.string, expected) && f.text.selectedRange() == r(inlineRange.location + 3, inlineRange.length)
                && f.surface.documentFormat == inlineFormat && undo.undoActionName == "Markdown Inline Code",
                "Code keeps whitespace, literal backticks, Unicode, selected text and CRLF")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, inlineOriginal) && !undo.canUndo && undo.canRedo,
                "One Undo restores the previous Markdown")
            try await c.events.perform { undo.redo() }; try await c.drain(f)
            try need(same(f.text.string, expected), "Redo restores the checked Markdown code span")
            f.owner.selectLanguage(.plain)
            try need(item.isHidden && !f.owner.validateUserInterfaceItem(item), "Markdown Inline Code is unavailable in plain text")
            try await c.events.perform { _ = NSApp.sendAction(action, to: item.target, from: item) }
            try await c.drain(f)
            try need(same(f.text.string, expected), "a stale Markdown command leaves plain text alone")
            for (source, selected) in [("Next line\nmore", "line\nmore"),
                ("```sh\ncommand\n```", "command"), (#"Use \literal"#, "literal")] {
                let selectedRange = (source as NSString).range(of: selected)
                try need(EditorLineCommands.plan(.markdownFormat(.inlineCode), text: source, selection: selectedRange,
                    maximumBytes: 4096) == .refused(.noMarkdownFormat(.inlineCode)),
                    "refuse where the selection cannot become one Markdown code span")
            }
            let short = "Read token"
            let word = (short as NSString).range(of: "token")
            try need(EditorLineCommands.plan(.markdownFormat(.inlineCode), text: short, selection: word,
                maximumBytes: short.utf8.count) == .refused(.tooLarge),
                "code span obeys the ordinary edit byte bound")
            let combiningTick = "`\u{301}literal"
            let tickDraft = "Read " + combiningTick
            let tickRange = (tickDraft as NSString).range(of: combiningTick)
            guard case .replace(let edit) = EditorLineCommands.plan(.markdownFormat(.inlineCode), text: tickDraft,
                selection: tickRange, maximumBytes: 4096) else { throw Failure(stage: "Markdown code after a combining backtick") }
            try need(same(edit.text, "`` " + combiningTick + " ``"),
                "ASCII delimiters stay separate even when attached to a combining mark")
        }
        let phrase = "e\u{301} 🧭"
        let markdown = "# Draft\n\nRead \(phrase) today.\n"
        let phraseRange = (markdown as NSString).range(of: phrase)
        let markdownFormat = TextDocumentFormat(bom: true, lineEnding: .crlf)
        await c.check("native-Markdown-toolbar-shortcuts-and-Undo", value: try .edited(markdown, format: markdownFormat),
                      selection: phraseRange) { f in
            f.owner.selectLanguage(.markdown)
            guard let bold = UIVerification.menuItem("Edit", "Surround Selection", "Bold"),
                  let content = f.native.contentView,
                  let italic = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton })
                    .first(where: { $0.accessibilityIdentifier() == "editor-markdown-italic" }),
                  let strike = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton })
                    .first(where: { $0.accessibilityIdentifier() == "editor-markdown-strikethrough" }),
                  let link = UIVerification.menuItem("Edit", "Surround Selection", "Insert Markdown Link…"),
                  let undo = f.text.undoManager else { throw Failure(stage: "Markdown formatting controls") }
            try need(!bold.isHidden && f.owner.validateUserInterfaceItem(bold) && italic.isEnabled && !italic.isHiddenOrHasHiddenAncestor,
                "Markdown controls are available for a selected span")
            let key = UIVerification.key("b", code: 11, flags: [.command], window: f.native)
            try await c.events.perform {
                try need(NSApp.mainMenu?.performKeyEquivalent(with: key) == true, "Command-B reaches the Markdown menu")
            }; try await c.drain(f)
            let strong = markdown.replacingOccurrences(of: phrase, with: "**\(phrase)**")
            try need(same(f.text.string, strong) && f.text.selectedRange() == r(phraseRange.location + 2, phraseRange.length)
                && undo.undoActionName == "Bold" && f.surface.documentFormat == markdownFormat,
                "Bold preserves UTF-16 selection, format and neighboring text")
            try await c.events.perform { italic.performClick(nil) }; try await c.drain(f)
            let combined = markdown.replacingOccurrences(of: phrase, with: "***\(phrase)***")
            try need(same(f.text.string, combined) && undo.undoActionName == "Italic", "Italic toolbar styles the selected text")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, strong), "Italic has one native Undo")
            try await c.events.perform { undo.redo() }; try await c.drain(f)
            try need(same(f.text.string, combined), "Redo restores the exact combined style")
            try await c.events.perform {
                f.text.setSelectedRange((f.text.string as NSString).range(of: phrase))
                let shortcut = UIVerification.key("i", code: 34, flags: [.command], window: f.native)
                try need(NSApp.mainMenu?.performKeyEquivalent(with: shortcut) == true, "Command-I reaches the Markdown menu")
            }; try await c.drain(f)
            try need(same(f.text.string, strong), "Selecting the complete span toggles Italic off")
            try await c.events.perform { strike.performClick(nil) }; try await c.drain(f)
            let crossed = markdown.replacingOccurrences(of: phrase, with: "**~~\(phrase)~~**")
            try need(same(f.text.string, crossed) && undo.undoActionName == "Strikethrough", "Strikethrough keeps nested Bold and text")
            try await c.events.perform { strike.performClick(nil) }; try await c.drain(f)
            try need(same(f.text.string, strong), "Selecting the full Strikethrough span toggles it off")

            let url = "https://example.invalid/guide(a)#section"
            try need(f.owner.validateUserInterfaceItem(link), "Link command admits selected Markdown text")
            try await c.events.perform {
                let key = UIVerification.key("k", code: 40, flags: [.command], window: f.native)
                try need(NSApp.mainMenu?.performKeyEquivalent(with: key) == true, "Command-K reaches Insert Markdown Link")
            }
            try await wait("native Markdown Link sheet") { f.native.attachedSheet != nil }
            guard let sheet = f.native.attachedSheet, let view = sheet.contentView,
                  let field = UIVerification.viewTree(from: view).compactMap({ $0 as? NSTextField })
                    .first(where: { $0.accessibilityLabel() == "Link destination" }),
                  let insert = UIVerification.viewTree(from: view).compactMap({ $0 as? NSButton })
                    .first(where: { $0.title == "Insert Link" }) else { throw Failure(stage: "Markdown link sheet controls") }
            try need(!insert.isEnabled, "An empty destination cannot insert a link")
            try await c.events.perform {
                try need(sheet.makeFirstResponder(field), "Focus link destination")
                guard let editor = field.currentEditor() as? NSTextView else { throw Failure(stage: "Markdown link field editor") }
                editor.insertText(url, replacementRange: editor.selectedRange())
                try need(insert.isEnabled, "Valid link destination enables Insert")
                insert.performClick(nil)
            }
            let linked = strong.replacingOccurrences(of: phrase, with: "[\(phrase)](<\(url)>)")
            try await wait("native Markdown Link inserted") { f.native.attachedSheet == nil && same(f.text.string, linked) }
            try await c.drain(f)
            try need(f.text.selectedRange() == (linked as NSString).range(of: phrase)
                     && f.surface.documentFormat == markdownFormat, "Markdown Link keeps the label selection, Bold and line format")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, strong), "One native Undo removes the link")
            f.owner.selectLanguage(.plain)
            let currentBold = UIVerification.menuItem("Edit", "Surround Selection", "Bold")
            let currentLink = UIVerification.menuItem("Edit", "Surround Selection", "Insert Markdown Link…")
            try need(currentBold?.isHidden == true && currentLink?.isHidden == true
                && italic.isHiddenOrHasHiddenAncestor && !f.owner.validateUserInterfaceItem(bold), "Formatting is hidden in plain text")
            for (source, selected) in [("**already bold**", "bold"), ("A `code` block", "code"),
                ("line\nnext", "line\nnext"), ("See [label](https://example.invalid)", "label")] {
                let range = (source as NSString).range(of: selected)
                try need(EditorLineCommands.plan(.markdownFormat(.bold), text: source, selection: range, maximumBytes: 4096)
                    == .refused(.noMarkdownFormat(.bold)), "Uncertain formatting preserves the draft")
            }
            for destination in ["../guide.md#outline", "#section", "mailto:example@example.invalid"] {
                guard case .replace = EditorLineCommands.plan(.markdownLink(destination), text: markdown, selection: phraseRange,
                    maximumBytes: 4096) else { throw Failure(stage: "Supported local and email destinations remain editable") }
            }
            for destination in ["", "https:", "https://example.invalid/with spaces", "path>extra"] {
                try need(EditorLineCommands.plan(.markdownLink(destination), text: markdown, selection: phraseRange,
                    maximumBytes: 4096) == .refused(.noMarkdownLink), "Invalid link destination changes no text")
            }
        }
        let headingDraft = "  Read **\(phrase)** with `code`.\n\n# Another heading\n\nKeep this paragraph.\n"
        let headingSelection = (headingDraft as NSString).range(of: phrase)
        await c.check("native-Markdown-text-style-toolbar-menu-and-Undo",
                      value: try .edited(headingDraft, format: markdownFormat), selection: headingSelection) { f in
            f.owner.selectLanguage(.markdown)
            guard let body = UIVerification.menuItem("Edit", "Markdown Text Style", "Body Text"),
                  let bodyAction = body.action, let content = f.native.contentView,
                  let picker = UIVerification.viewTree(from: content).compactMap({ $0 as? NSPopUpButton })
                    .first(where: { $0.accessibilityIdentifier() == "editor-markdown-text-style" }),
                  let heading = picker.item(withTitle: "Heading 2"), let headingAction = heading.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "Markdown Text Style controls") }
            try need(picker.isEnabled && !picker.isHiddenOrHasHiddenAncestor && f.owner.validateUserInterfaceItem(heading),
                "Markdown heading choices are available in the toolbar")
            try need(EditorMarkdownBlockStyle.allCases.allSatisfy { style in
                picker.item(withTitle: style.title).map { f.owner.validateUserInterfaceItem($0) } == true
            }, "Every Markdown Text Style uses the block-style menu validator")
            let formatted = "  ## " + headingDraft.dropFirst(2)
            try await c.events.perform {
                try need(NSApp.sendAction(headingAction, to: heading.target, from: heading), "Heading 2 toolbar dispatch")
            }; try await c.drain(f)
            try need(same(f.text.string, formatted) && f.text.selectedRange() == r(headingSelection.location + 3, headingSelection.length)
                && f.surface.documentFormat == markdownFormat && undo.undoActionName == "Heading 2",
                "Heading preserves selection, inline content, surrounding blocks and storage format")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, headingDraft) && !undo.canUndo, "Heading has one Undo")
            try await c.events.perform { undo.redo() }; try await c.drain(f)
            try need(same(f.text.string, formatted), "Redo restores the exact heading")
            try await c.events.perform {
                f.text.setSelectedRange(r(headingSelection.location + 3))
                try need(f.owner.validateUserInterfaceItem(body) && NSApp.sendAction(bodyAction, to: body.target, from: body),
                    "Body Text works with a caret through the menu")
            }; try await c.drain(f)
            try need(same(f.text.string, headingDraft) && f.text.selectedRange() == r(headingSelection.location)
                && undo.undoActionName == "Body Text", "Body Text returns to the standalone paragraph")
            for (title, marker) in [("Bulleted List", "- "), ("Numbered List", "1. "), ("Quote", "> ")] {
                guard let style = picker.item(withTitle: title), let action = style.action else { throw Failure(stage: title) }
                try await c.events.perform {
                    try need(f.owner.validateUserInterfaceItem(style) && NSApp.sendAction(action, to: style.target, from: style),
                        "Markdown Text Style dispatch")
                }; try await c.drain(f)
                try need(same(f.text.string, "  " + marker + headingDraft.dropFirst(2))
                    && f.text.selectedRange() == r(headingSelection.location + marker.utf16.count)
                    && f.surface.documentFormat == markdownFormat && undo.undoActionName == title,
                    "\(title) preserves the surrounding draft")
            }
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, "  1. " + headingDraft.dropFirst(2)), "One Undo restores the numbered item")
            try await c.events.perform { undo.redo() }; try await c.drain(f)
            try need(same(f.text.string, "  > " + headingDraft.dropFirst(2)), "Redo restores the quote")
            guard let task = picker.item(withTitle: "Checklist Item"), let taskAction = task.action else {
                throw Failure(stage: "Markdown checklist Text Style")
            }
            try await c.events.perform {
                f.text.setSelectedRange(r(headingSelection.location + 2))
                try need(f.owner.validateUserInterfaceItem(task) && NSApp.sendAction(taskAction, to: task.target, from: task),
                    "Checklist Item is available in the Markdown Text Style toolbar")
            }; try await c.drain(f)
            try need(same(f.text.string, "  - [ ] " + headingDraft.dropFirst(2)), "Checklist Item preserves line markup")
            try need(f.text.selectedRange() == r(headingSelection.location + 6), "Checklist Item preserves the caret")
            try need(undo.undoActionName == "Checklist Item", "Checklist Item records one named Undo")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, "  > " + headingDraft.dropFirst(2)), "One Undo restores the previous Markdown style")
            let boldTask = "**First step**"
            guard case .replace(let taskEdit) = EditorLineCommands.plan(.markdownBlockStyle(.checklistItem),
                text: boldTask, selection: r(2, 10), maximumBytes: 4096) else {
                throw Failure(stage: "Checklist Item with leading emphasis")
            }
            try need(taskEdit.text == "- [ ] **First step**" && taskEdit.selection == r(8, 10),
                "Checklist insertion keeps a leading styled span intact")
            f.owner.selectLanguage(.plain)
            try need(picker.isHiddenOrHasHiddenAncestor && !f.owner.validateUserInterfaceItem(body),
                "Markdown Text Style is unavailable in plain text")
            for (source, selected) in [("```text\nsource\n```", "source"), ("- outer\n  - nested", "nested"),
                ("- First item\n\n- Second item", "Second"), ("> First line\n> Continued", "Continued"),
                ("wrapped\nparagraph\n", "paragraph"), ("Setext heading\n===\n", "Setext"),
                ("some text\n\nother text", "text\n\nother")] {
                let selection = (source as NSString).range(of: selected)
                try need(EditorLineCommands.plan(.markdownBlockStyle(.heading3), text: source, selection: selection, maximumBytes: 4096)
                    == .refused(.noMarkdownBlockStyle), "Unrelated blocks and multiline structures stay unchanged")
            }
            let trailing = "## Title ###\n\nKeep this paragraph."
            let converted = EditorLineCommands.plan(.markdownBlockStyle(.paragraph), text: trailing, selection: r(5), maximumBytes: 4096)
            guard case .replace(let edit) = converted else { throw Failure(stage: "Body Text with closing ATX markers") }
            try need(edit.text == "Title" && edit.selection == r(2), "Body Text removes the syntactic closing marker")
            let merged = "Introduction\n## Title\nKeep this paragraph."
            try need(EditorLineCommands.plan(.markdownBlockStyle(.paragraph), text: merged, selection: r(19), maximumBytes: 4096)
                == .refused(.noMarkdownBlockStyle), "Body Text does not merge neighboring blocks")
            let neighboringList = "Text\n\n- Existing item\n"
            try need(EditorLineCommands.plan(.markdownBlockStyle(.bulletedList), text: neighboringList, selection: r(0), maximumBytes: 4096)
                == .refused(.noMarkdownBlockStyle), "A new list item does not merge into a neighboring list")
        }
        let code = "let sample = \"🧭\"\nprint(\"```\")"
        let codeDraft = "# Sample\n\n\(code)\n\n---\n\nKeep **this text**.\n"
        let codeSelection = (codeDraft as NSString).range(of: code + "\n")
        await c.check("native-Markdown-code-block-preserves-selected-source",
                      value: try .edited(codeDraft, format: markdownFormat), selection: codeSelection) { f in
            f.owner.selectLanguage(.markdown)
            let command = EditorLineCommand.markdownBlockStyle(.codeBlock)
            guard let item = UIVerification.menuItem("Edit", "Markdown Text Style", "Code Block"),
                  let action = item.action, let undo = f.text.undoManager else { throw Failure(stage: "Markdown Code Block menu") }
            let fenced = "# Sample\n\n````\n\(code)\n````\n\n---\n\nKeep **this text**.\n"
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(item) && NSApp.sendAction(action, to: item.target, from: item),
                    "Code Block uses the native Text Style command")
            }
            try await c.drain(f)
            try need(same(f.text.string, fenced) && f.text.selectedRange() == r(codeSelection.location + 5, codeSelection.length)
                && undo.undoActionName == "Code Block" && f.surface.documentFormat == markdownFormat,
                "Use a longer fence and keep the selected source and storage format")
            guard case .document(let blocks) = EditorDocumentPreview.prepare(fenced, format: .markdown, cancelled: { false }) else {
                throw Failure(stage: "Fenced draft preview")
            }
            try need(blocks.filter { $0.kind == .code }.map { $0.spans.map(\.text).joined() } == [code + "\n"],
                "Preview renders the original selection as one literal block")
            try await c.events.perform { undo.undo() }
            try await c.drain(f)
            try need(same(f.text.string, codeDraft) && !undo.canUndo, "Code Block has one Undo")
            let blank = "Above\n\nBelow"
            guard case .replace(let empty) = EditorLineCommands.plan(command, text: blank, selection: r(6), maximumBytes: 4096) else {
                throw Failure(stage: "Code Block on a blank line")
            }
            try need(empty.text == "```\n\n```" && empty.selection == r(10), "A blank line leaves the caret inside its code block")
            try need(EditorLineCommands.plan(command, text: "```\n\nExisting\n```", selection: r(4), maximumBytes: 4096)
                == .refused(.noMarkdownCodeBlock), "A blank line inside an existing fence leaves the draft alone")
            for (draft, selected) in [("Wrapped\nparagraph\n", "paragraph"), (code, "sample"),
                ("See [this][note].\n\n[note]: https://example.invalid/\n\nAfter", "[note]: https://example.invalid/")] {
                let selection = (draft as NSString).range(of: selected)
                try need(EditorLineCommands.plan(command, text: draft, selection: selection, maximumBytes: 4096)
                    == .refused(.noMarkdownCodeBlock), "Leave partial blocks, partial lines and outside links unchanged")
            }
        }
        let checklist = "# Tasks\n\n- [ ] **\(phrase)**\n- [X] Follow-up\n\n```text\n- [ ] Literal\n```\n"
        let taskSelection = (checklist as NSString).range(of: phrase)
        let firstTask = (checklist as NSString).range(of: "[ ]")
        let checked = (checklist as NSString).replacingCharacters(in: firstTask, with: "[x]")
        await c.check("native-Markdown-checklist-retains-selection-and-Undo",
                      value: try .edited(checklist, format: markdownFormat), selection: taskSelection) { f in
            f.owner.selectLanguage(.markdown)
            guard let toggle = UIVerification.menuItem("Edit", "Markdown Text Style", "Toggle Checklist Item"),
                  let action = toggle.action, let undo = f.text.undoManager else { throw Failure(stage: "Markdown checklist menu") }
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(toggle) && NSApp.sendAction(action, to: toggle.target, from: toggle),
                    "Native checklist action is available for the selected Markdown line")
            }; try await c.drain(f)
            try need(same(f.text.string, checked) && f.text.selectedRange() == taskSelection
                && undo.undoActionName == "Toggle Checklist Item" && f.surface.documentFormat == markdownFormat,
                "Only the first item marker changed and the native selection stayed in place")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, checklist) && !undo.canUndo, "The checklist action has one Undo")
            try await c.events.perform { undo.redo() }; try await c.drain(f)
            try need(same(f.text.string, checked), "Redo checks the exact same item")
            for (draft, markers) in [(checklist, ["☐", "☑"]), (checked, ["☑", "☑"])] {
                guard case .document(let blocks) = EditorDocumentPreview.prepare(draft, format: .markdown, cancelled: { false }) else {
                    throw Failure(stage: "Checklist preview parsed the generated source")
                }
                try need(blocks.compactMap(\.listMarker) == markers
                    && blocks.contains { $0.kind == .code && $0.spans.map(\.text).joined().contains("[ ] Literal") },
                    "Only parsed list markers become checkboxes in the read-only preview")
            }
            for (draft, word) in [(checklist, "Literal"), ("- \\[ ] Escaped", "Escaped"),
                 ("- [ ] Could become linked\n\n[x]: https://example.invalid/\n", "Could")] {
                let selection = (draft as NSString).range(of: word)
                try need(EditorLineCommands.plan(.toggleMarkdownTask, text: draft, selection: selection, maximumBytes: 4096)
                    == .refused(.noMarkdownTask), "Code, escaped brackets and changing link meanings refuse the toggle")
            }
        }
        let sortable = "keep\nitem10\nitem2\nItem2\nitem1\ntail"
        await c.check("native-selected-natural-sort-stable-ties-Undo", value: try value(sortable),
                      selection: (sortable as NSString).range(of: "item10\nitem2\nItem2\nitem1\n")) { f in
            try await c.events.perform { try f.send(6) }; try await c.drain(f)
            let ascending = "keep\nitem1\nitem2\nItem2\nitem10\ntail"
            try need(same(f.text.string, ascending) && f.edits == 1, "sort-selection-changed-surroundings-or-numeric-ties")
            guard let undo = f.text.undoManager else { throw Failure(stage: "sort-native-Undo") }
            try need(undo.undoActionName == "Sort Lines Ascending", "sort-native-Undo-name")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, sortable) && !undo.canUndo, "sort-not-one-native-Undo")
            try await c.events.perform { undo.redo() }; try await c.drain(f)
            // Native Redo leaves a caret at the replaced region's end. Select
            // the lines again, as a user does before another sort command.
            try await c.events.perform {
                f.text.setSelectedRange((f.text.string as NSString).range(of: "item1\nitem2\nItem2\nitem10\n"))
                try f.send(7)
            }; try await c.drain(f)
            try need(same(f.text.string, sortable) && undo.undoActionName == "Sort Lines Descending", "descending-sort-or-stable-ties")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, ascending), "descending-sort-Undo")
            try need(EditorLineCommands.plan(.sortSelectedLines(descending: false), text: "only\nnext", selection: r(1), maximumBytes: 32) == .unchanged,
                "caret-only-sort-changed-document")
        }
        let padded = "  🧭  \t\nkeep\u{00a0}\n \t\nlast\t"
        await c.check("native-trim-whitespace-Unicode-selection-Undo", value: try value(padded),
                      selection: (padded as NSString).range(of: "🧭  \t")) { f in
            try await c.events.perform { try f.send(8) }; try await c.drain(f)
            let trimmed = "  🧭\nkeep\u{00a0}\n\nlast"
            try need(same(f.text.string, trimmed) && f.text.selectedRange() == r(2, 2) && f.edits == 1,
                "trim-lost-indentation-newlines-nonbreaking-space-or-Unicode-selection")
            guard let undo = f.text.undoManager else { throw Failure(stage: "trim-native-Undo") }
            try need(undo.undoActionName == "Trim Trailing Whitespace", "trim-native-Undo-name")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, padded) && !undo.canUndo, "trim-not-one-native-Undo")
            try await c.events.perform { undo.redo() }; try await c.drain(f)
            let edits = f.edits
            try await c.events.perform { try f.send(8) }; try await c.drain(f)
            try need(same(f.text.string, trimmed) && f.edits == edits, "repeated-trim-created-edit")
        }
        let json = "{\"z\":9007199254740993,\"z\":-0,\"name\":\"Orion 🧭\\n\",\"array\":[true,null,{\"v\":1e+09}]}"
        await c.check("native-JSON-format-compact-Undo-tokens-selection", value: try value(json),
                      selection: (json as NSString).range(of: "Orion 🧭")) { f in
            guard let edit = UIVerification.menuItem("Edit", "JSON")?.submenu,
                  let format = edit.item(withTitle: "Format JSON"), let compact = edit.item(withTitle: "Compact JSON"),
                  let action = format.action, let content = f.native.contentView,
                  let toolbar = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton })
                    .first(where: { $0.accessibilityIdentifier() == "editor-format-json" }) else { throw Failure(stage: "actual-JSON-menu-and-toolbar") }
            try need(!f.owner.validateUserInterfaceItem(format), "non-JSON-format-disabled")
            try need(toolbar.isHiddenOrHasHiddenAncestor, "JSON formatter is absent for plain text")
            f.owner.selectLanguage(.json)
            try need(f.owner.validateUserInterfaceItem(format) && toolbar.isEnabled && !toolbar.isHiddenOrHasHiddenAncestor,
                "JSON formatter is available in both the toolbar and menu")
            try await c.events.perform { toolbar.performClick(nil) }
            try await c.drain(f)
            let formatted = f.text.string
            try need(formatted.contains("\n    \"z\": 9007199254740993,") && formatted.contains("\"z\": -0,")
                && formatted.contains("\"v\": 1e+09") && formatted.contains("Orion 🧭\\n")
                && (formatted as NSString).substring(with: f.text.selectedRange()) == "Orion 🧭", "JSON-format-changed-tokens-or-selection")
            guard let undo = f.text.undoManager else { throw Failure(stage: "JSON-Undo-manager") }
            try need(undo.undoActionName == "Format JSON" && f.edits == 1, "JSON-not-one-native-edit")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, json) && !undo.canUndo, "JSON-Undo-lost-original")
            try await c.events.perform { undo.redo() }; try await c.drain(f)
            try need(same(f.text.string, formatted), "JSON-Redo-lost-formatted")
            try await c.events.perform { try need(NSApp.sendAction(action, to: compact.target, from: compact), "native-JSON-compact-action") }
            try await c.drain(f)
            try need(same(f.text.string, json) && undo.undoActionName == "Compact JSON", "compact-JSON-lost-original-token-spellings")
            f.owner.selectLanguage(.jsonc)
            try need(f.owner.validateUserInterfaceItem(format), "JSONC-format-enabled")
            try need(EditorJSONFormatting.plan(.indented(.fresh), text: "{\"x\":[1,2,3]}", selection: r(0), maximumBytes: 13) == .refused(.tooLarge), "formatted-byte-cap")
            try need(EditorJSONFormatting.plan(.compact, text: json, selection: r(Int.max, Int.max), maximumBytes: 1024) == .refused(.invalidSelection), "format-range-overflow")
        }
        let jsonc = "// Keep this configuration comment.\n{\"n\":9007199254740993,/* Keep 🧭 exactly. */\"name\":\"Orion 🧭\",\"url\":\"https://example.invalid/*literal*/\",\"array\":[true,null,],\"n\":-0,} // Keep the ending.\n"
        await c.check("native-JSONC-comments-trailing-commas-compact-Undo", value: try value(jsonc),
                      selection: (jsonc as NSString).range(of: "Orion 🧭")) { f in
            f.owner.selectLanguage(.jsonc)
            guard let menu = UIVerification.menuItem("Edit", "JSON")?.submenu,
                  let format = menu.item(withTitle: "Format JSON"), let compact = menu.item(withTitle: "Compact JSON"),
                  let action = format.action, let undo = f.text.undoManager else { throw Failure(stage: "JSONC-native-menu") }
            try await c.events.perform { try need(NSApp.sendAction(action, to: format.target, from: format), "JSONC-format-action") }
            try await c.drain(f)
            let formatted = f.text.string
            try need(formatted.contains("// Keep this configuration comment.\n{\n    \"n\": 9007199254740993,")
                && formatted.contains("/* Keep 🧭 exactly. */") && formatted.contains("\"url\": \"https://example.invalid/*literal*/\"")
                && formatted.contains("        null,\n    ],") && formatted.contains("\"n\": -0,\n}")
                && formatted.contains("// Keep the ending.\n")
                && (formatted as NSString).substring(with: f.text.selectedRange()) == "Orion 🧭",
                "JSONC-format-lost-comments-token-spellings-trailing-commas-or-Unicode-selection")
            try need(f.edits == 1 && undo.undoActionName == "Format JSON", "JSONC-single-native-edit")
            if let evidence = c.evidenceDirectory {
                let value = try value(formatted), generation = f.surface.generation
                let syntax = await Task.detached { TextSyntax.color(value, language: .jsonc) }.value
                try need(f.surface.present(value, syntax: syntax, lines: EditorLineIndex(formatted), for: generation),
                         "JSONC-native-syntax-and-line-number-presentation")
                try await GlassVerification.captureOwnedWindow(f.native, to: evidence.appendingPathComponent("jsonc-formatted.png"))
                c.capturedJSONC = true
            }
            try need(EditorJSONFormatting.plan(.indented(.fresh), text: formatted, selection: f.text.selectedRange(),
                maximumBytes: 4096, allowsComments: true) == .unchanged, "JSONC-format-is-not-idempotent")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, jsonc) && !undo.canUndo, "JSONC-Undo-lost-authored-text")
            try await c.events.perform { undo.redo() }; try await c.drain(f)
            try need(same(f.text.string, formatted), "JSONC-Redo-lost-formatted-text")
            try await c.events.perform { try need(NSApp.sendAction(action, to: compact.target, from: compact), "JSONC-compact-action") }
            try await c.drain(f)
            let compacted = f.text.string
            try need(compacted.contains("// Keep this configuration comment.\n{")
                && compacted.contains("/* Keep 🧭 exactly. */") && compacted.contains("\"array\":[true,null,],\"n\":-0,}")
                && compacted.contains("// Keep the ending.") && undo.undoActionName == "Compact JSON",
                "JSONC-compact-lost-comments-trailing-commas-or-line-comment-terminator")
            try need(EditorJSONFormatting.plan(.compact, text: compacted, selection: r(0), maximumBytes: 4096,
                allowsComments: true) == .unchanged, "JSONC-compact-is-not-idempotent")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, formatted), "JSONC-compact-Undo")
            for invalid in ["{\"x\":1, /* unfinished", "[1,,]", "[,]", "{,}", "{\"x\":/* no value */}"] {
                try need(grammarIssue(EditorJSONFormatting.plan(.compact, text: invalid, selection: r(0), maximumBytes: 4096,
                    allowsComments: true)) != nil, "JSONC-invalid-text-must-stay-unchanged")
            }
            for inline in ["{/* empty */}", "{\"x\":/* before */[1,/* middle */2,/* last */],}",
                           "{\"x\":1// retain newline before comma\n,\"y\":true}"] {
                guard case .replace(let first) = EditorJSONFormatting.plan(.indented(.fresh), text: inline,
                    selection: r(0), maximumBytes: 4096, allowsComments: true) else {
                    throw Failure(stage: "JSONC-inline-comment-format")
                }
                try need(EditorJSONFormatting.plan(.indented(.fresh), text: first.text, selection: r(0),
                    maximumBytes: 4096, allowsComments: true) == .unchanged, "JSONC-inline-comment-idempotence")
            }
            try need(grammarIssue(EditorJSONFormatting.plan(.compact, text: jsonc, selection: r(0), maximumBytes: 4096)) != nil,
                "Strict-JSON-must-not-silently-enable-comments")
            for trailing in ["[1,]", "{\"x\": 1,}"] {
                try need(grammarIssue(EditorJSONFormatting.plan(.indented(.fresh), text: trailing, selection: r(0), maximumBytes: 4096)) != nil,
                    "Strict formatting must refuse Foundation's trailing-comma extension")
            }
        }
        await c.check("native-invalid-JSON-preserved-with-readable-notice", value: try value("{\"x\": }"), selection: r(0)) { f in
            f.owner.selectLanguage(.json)
            var preferences = EditorPreferences()
            preferences.showsLiveSyntaxIssues = false
            f.owner.applyEditorPreferences(preferences, pointSize: 13)
            guard let item = UIVerification.menuItem("Edit", "JSON", "Format JSON"),
                  let action = item.action else { throw Failure(stage: "invalid-JSON-menu") }
            var notices = 0
            let previous = f.surface.lineCommands.onNotice
            f.surface.lineCommands.onNotice = { notice in previous?(notice); notices += 1 }
            try await c.events.perform { try need(NSApp.sendAction(action, to: item.target, from: item), "invalid-JSON-action") }
            try await c.drain(f)
            try need(same(f.text.string, "{\"x\": }") && f.edits == 0 && f.text.undoManager?.canUndo == false && notices == 1
                && f.surface.issues.first?.offset == 6 && f.text.diagnosticRanges == [r(6, 1)],
                "invalid-JSON-was-edited-or-unexplained")
        }
        let incompleteDraft = "{\"series\":[1 2,{\"value\":}] \"label\":\"unfinished 🧭 "
        await c.check("native-incomplete-JSON-indents-reports-and-undoes", value: try value(incompleteDraft),
                      selection: (incompleteDraft as NSString).range(of: "🧭")) { f in
            f.owner.selectLanguage(.json)
            guard let item = UIVerification.menuItem("Edit", "JSON", "Indent JSON as Written"),
                  let action = item.action, let undo = f.text.undoManager else { throw Failure(stage: "incomplete-JSON-menu") }
            try await c.events.perform { try need(NSApp.sendAction(action, to: item.target, from: item), "incomplete-JSON-action") }
            try await c.drain(f)
            let formatted = f.text.string
            try need(formatted.hasPrefix("{\n") && formatted.contains("\n        1\n        2,")
                && formatted.contains("\n    ]\n    \"label\":") && formatted.hasSuffix("\"unfinished 🧭 ")
                && formatted.contains("\"value\":") && formatted != incompleteDraft
                && f.text.selectedRange() == (formatted as NSString).range(of: "🧭")
                && !f.text.diagnosticRanges.isEmpty && f.owner.navigationStatus.contains("Line")
                && f.edits == 1 && undo.undoActionName == "Indent JSON as Written",
                "partial-format-changed-tokens-or-lost-diagnostic")
            let commentDraft = #"{"first":"x y" /* Keep */ "next" /* key */ : true}"#
            guard case .replace(let layout) = EditorJSONFormatting.plan(.asWritten(.fresh), text: commentDraft,
                selection: r(0), maximumBytes: 4096, allowsComments: true) else {
                throw Failure(stage: "partial JSONC layout")
            }
            try need(layout.text == "{\n    \"first\": \"x y\" /* Keep */\n    \"next\" /* key */ : true\n}"
                && EditorJSONFormatting.plan(.asWritten(.fresh), text: layout.text, selection: r(0),
                    maximumBytes: 4096, allowsComments: true) == .unchanged,
                "incomplete object keeps its raw values, comment positions and missing comma through repeated format")
            try await c.events.perform { undo.undo() }
            try await c.drain(f)
            try need(same(f.text.string, incompleteDraft) && f.text.diagnosticRanges.isEmpty && f.edits == 2,
                "partial-format-did-not-undo-or-clear-stale-diagnostic")
        }
        try await formatJSONBlock(c)
        try await moveJSONItem(c)
        let checkBlockDraft = """
        {
          "title": "Atlas 🧭",
          "valid": [10,20],
          "broken": [ true
            false ],
          "draft": "unfinished
        """
        let checkBlockText = checkBlockDraft as NSString
        await c.check("native-JSON-block-check-keeps-its-own-syntax-and-exact-location",
                      value: try value(checkBlockDraft), selection: r(checkBlockText.range(of: "10").location)) { f in
            f.owner.selectLanguage(.json)
            try await f.presentCurrentSyntax(.json)
            guard let check = UIVerification.menuItem("Edit", "JSON", "Check JSON Block"), let action = check.action,
                  let repair = UIVerification.menuItem("Edit", "JSON", "Repair Missing Delimiter") else {
                throw Failure(stage: "JSON block check commands")
            }
            let comma = NSMaxRange(checkBlockText.range(of: "true"))
            try need(f.surface.issues.first?.offset == comma, "A live issue outside the first block already exists")
            @MainActor func checkSelectedBlock() async throws {
                try await c.events.perform {
                    try need(f.owner.validateUserInterfaceItem(check)
                        && NSApp.sendAction(action, to: check.target, from: check), "Check JSON Block dispatch")
                }
            }
            try await checkSelectedBlock()
            try await wait("valid block checked on its own") {
                f.owner.navigationStatus == "This JSON block has no syntax issues."
            }
            try need(f.surface.issues.first?.offset == comma && f.native.attachedSheet == nil,
                "A checked valid block leaves the unrelated live issue visible")
            f.text.setSelectedRange(r(checkBlockText.range(of: "false").location))
            try await checkSelectedBlock()
            try await wait("invalid block reports the document position") {
                f.text.selectedRange() == r(comma) && f.owner.navigationStatus.contains("comma")
            }
            try need(f.surface.issues.first?.line == 4 && f.text.diagnosticRanges == [r(comma - 1, 1)]
                && !f.owner.validateUserInterfaceItem(repair) && f.native.attachedSheet == nil
                && same(f.text.string, checkBlockDraft) && f.edits == 0 && f.text.undoManager?.canUndo == false,
                "Block checking jumps to the real occurrence and makes no repair or edit")
            let elsewhere = r(checkBlockText.range(of: "title").location)
            try await c.events.perform {
                try need(NSApp.sendAction(action, to: check.target, from: check), "Start a second block check")
                f.text.setSelectedRange(elsewhere)
            }
            try await wait("stale block check released navigation") { f.owner.validateUserInterfaceItem(check) }
            try need(f.text.selectedRange() == elsewhere && f.edits == 0, "A new caret location supersedes a block check")
        }
        let syntaxDraft = "{\n    // Generated\n    \"label🧭\" false\n}"
        await c.check("native-JSON-check-reveals-one-issue-without-a-sheet-or-edit", value: try value(syntaxDraft), selection: r(0)) { f in
            f.owner.selectLanguage(.jsonc)
            guard let item = UIVerification.menuItem("Edit", "JSON", "Check JSON"), let content = f.native.contentView,
                  let toolbar = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton })
                    .first(where: { $0.accessibilityIdentifier() == "editor-check-json" }) else {
                throw Failure(stage: "JSON-check-menu-and-toolbar")
            }
            try need(f.owner.validateUserInterfaceItem(item) && toolbar.isEnabled && !toolbar.isHiddenOrHasHiddenAncestor,
                "JSON check is available in both the toolbar and menu")
            try await c.events.perform { toolbar.performClick(nil) }
            let offset = NSMaxRange((syntaxDraft as NSString).range(of: #""label🧭""#))
            try await wait("JSON-check-exact-issue-location") {
                f.native.attachedSheet == nil && f.text.selectedRange() == r(offset)
            }
            try need(!f.text.diagnosticRanges.isEmpty, "JSON check did not mark its issue inline")
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-json-check.png"))
            }
            try need(same(f.text.string, syntaxDraft) && f.edits == 0 && f.text.undoManager?.canUndo == false
                && f.owner.navigationStatus.contains("colon"), "JSON-check-mutated-or-lost-the-draft")
        }
        let csv = "Name,Note,Tag\r\n🧭,\"North\r\nWest\",N\r\nSecond,,Tail\r\n"
        await c.check("native-go-to-cell-selects-exact-CSV-source", value: try value(csv), selection: r(0)) { f in
            f.owner.selectLanguage(.csv)
            try await f.presentCurrentSyntax(.csv)
            guard let command = UIVerification.menuItem("Go", "Go to Cell…"), let action = command.action,
                  let copy = UIVerification.menuItem("Go", "Copy Cell Address"), let copyAction = copy.action,
                  let a1 = EditorDelimitedPreview.CellAddress("A1"), let b2 = EditorDelimitedPreview.CellAddress("B2")
            else { throw Failure(stage: "Go to Cell menu") }
            if case .found(let range) = EditorDelimitedPreview.locateCell(b2, in: csv, delimiter: .comma, cancelled: { false }) {
                try need(range == (csv as NSString).range(of: "\"North\r\nWest\""), "CSV byte mapping preserves a quoted CRLF")
            } else { throw Failure(stage: "CSV CRLF") }
            let tabbed = "\"literal\"\t🧭\r\nlast\t"
            if case .found(let range) = EditorDelimitedPreview.locateCell(a1, in: tabbed, delimiter: .tab, cancelled: { false }) {
                try need(range == r(0, 9), "TSV keeps quoted source characters literal")
            } else { throw Failure(stage: "TSV A1") }
            if case .unavailable(let issue) = EditorDelimitedPreview.locateCell(a1, in: "\"unclosed", delimiter: .comma, cancelled: { false }) {
                try need(issue.contains("closing quote"), "CSV navigation uses the shared syntax error")
            } else { throw Failure(stage: "invalid CSV") }
            try need(EditorDelimitedPreview.CellAddress("2B") == nil && EditorDelimitedPreview.CellAddress("B0") == nil,
                     "A cell needs a column and positive row")
            @MainActor func jump(_ address: String) async throws {
                try await c.events.perform {
                    try need(f.owner.validateUserInterfaceItem(command)
                        && NSApp.sendAction(action, to: command.target, from: command), "Open the native cell command")
                }
                try await wait("Go to Cell field") { f.native.attachedSheet?.isKeyWindow == true
                    && (f.native.attachedSheet?.firstResponder as? NSTextView)?.isFieldEditor == true }
                guard let sheet = f.native.attachedSheet, let field = sheet.firstResponder as? NSTextView else {
                    throw Failure(stage: "Go to Cell sheet")
                }
                try await c.events.perform {
                    field.insertText(address, replacementRange: field.selectedRange())
                    sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet))
                }
            }
            let source = f.text.string as NSString
            let quoted = source.range(of: "\"North\nWest\"")
            try need(quoted.location != NSNotFound, "The editor presents normalized line endings")
            try await jump("b2")
            try await wait("Select the exact quoted multiline cell") { f.text.selectedRange() == quoted }
            let empty = r(source.range(of: "Second,,Tail").location + "Second,".utf16.count)
            try await jump("B3")
            try await wait("Place the caret at the empty field") { f.text.selectedRange() == empty }
            try await jump("D3")
            try await wait("Missing cell is reported without moving") { f.owner.navigationStatus.contains("D3 is outside") }
            try need(f.text.selectedRange() == empty && same(f.text.string, csv.replacingOccurrences(of: "\r\n", with: "\n"))
                && f.edits == 0 && f.text.undoManager?.canUndo == false, "Cell navigation leaves source and Undo unchanged")
            let clipboard = NSPasteboard.withUniqueName()
            f.owner.navigationPasteboardForVerification = clipboard
            defer { f.owner.navigationPasteboardForVerification = nil; clipboard.releaseGlobally() }
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(copy) && NSApp.sendAction(copyAction, to: copy.target, from: copy),
                    "Copy the empty cell's address")
            }
            try await wait("Empty cell address") { clipboard.string(forType: .string) == "B3" }
            f.text.setSelectedRange(quoted)
            try await c.events.perform {
                try need(NSApp.sendAction(copyAction, to: copy.target, from: copy), "Copy the multiline cell's address")
            }
            try await wait("Multiline cell address") { clipboard.string(forType: .string) == "B2" }
            try need(f.text.selectedRange() == quoted, "Copy Cell Address moved the source selection")
            f.text.setSelectedRange(r(quoted.location, quoted.length + 2))
            try await c.events.perform { try need(NSApp.sendAction(copyAction, to: copy.target, from: copy), "Reject a multi-cell selection") }
            try await wait("Multiple selected cells refused") { f.owner.navigationStatus.contains("within one table cell") }
            try need(clipboard.string(forType: .string) == "B2", "An invalid selection changed the clipboard")
            f.text.setSelectedRange(empty)
            try await c.events.perform {
                try need(NSApp.sendAction(copyAction, to: copy.target, from: copy), "Start a cell address copy")
                clipboard.clearContents()
                try need(clipboard.setString("newer generated copy", forType: .string), "Replace the fixture clipboard revision")
            }
            try await wait("Changed clipboard revision refused") { f.owner.navigationStatus.contains("clipboard changed") }
            try need(clipboard.string(forType: .string) == "newer generated copy" && f.edits == 0
                && f.text.undoManager?.canUndo == false, "Cell copy altered newer clipboard content or the draft")
        }
        let pointerDocument = """
        {
          "a/b": [
            // Keep array order.
            true,
            {"~": "Atlas 🧭"},
          ],
        }
        """
        await c.check("native-JSON-pointer-jump-and-copy-preserve-the-draft", value: try value(pointerDocument),
                      selection: r(0)) { f in
            f.owner.selectLanguage(.jsonc)
            try await f.presentCurrentSyntax(.jsonc)
            guard let command = UIVerification.menuItem("Go", "Go to JSON Pointer…"), let action = command.action,
                  let copy = UIVerification.menuItem("Edit", "JSON", "Copy JSON Pointer"), let copyAction = copy.action else {
                throw Failure(stage: "JSON pointer menu")
            }
            let clipboard = NSPasteboard.withUniqueName()
            f.owner.navigationPasteboardForVerification = clipboard
            defer { f.owner.navigationPasteboardForVerification = nil; clipboard.releaseGlobally() }
            try need(f.surface.toggleCodeFold(on: 2) && f.surface.isCodeFolded(on: 2), "Fold the generated array")
            @MainActor func jump(_ path: String) async throws {
                try await c.events.perform {
                    try need(f.owner.validateUserInterfaceItem(command)
                        && NSApp.sendAction(action, to: command.target, from: command), "Open normal JSON pointer command")
                }
                try await wait("JSON pointer field is ready") { f.native.attachedSheet?.isKeyWindow == true
                    && (f.native.attachedSheet?.firstResponder as? NSTextView)?.isFieldEditor == true }
                guard let sheet = f.native.attachedSheet, let field = sheet.firstResponder as? NSTextView else {
                    throw Failure(stage: "JSON pointer input sheet")
                }
                try await c.events.perform {
                    field.insertText(path, replacementRange: field.selectedRange())
                    sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet))
                }
            }
            try await jump("#/a~1b/1/~0")
            let found = (pointerDocument as NSString).range(of: #""Atlas 🧭""#).location
            try await wait("JSON pointer opens the exact Unicode value") {
                f.native.attachedSheet == nil && f.text.selectedRange() == r(found)
            }
            try need(!f.surface.isCodeFolded(on: 2), "Pointer navigation reveals its folded value")
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(copy)
                    && NSApp.sendAction(copyAction, to: copy.target, from: copy), "Copy the pointer with its ordinary menu action")
            }
            try await wait("Copy writes the reversible escape spelling") { clipboard.string(forType: .string) == "/a~1b/1/~0" }
            try await c.events.perform {
                try need(NSApp.sendAction(copyAction, to: copy.target, from: copy), "Start a second bounded Copy")
                clipboard.clearContents()
                clipboard.setString("new clipboard content", forType: .string)
            }
            try await wait("Copy refuses a newer clipboard") { f.owner.navigationStatus.contains("clipboard changed") }
            try need(clipboard.string(forType: .string) == "new clipboard content", "Keep the newer clipboard contents")
            guard let structureCommand = UIVerification.menuItem("View", "JSONC Structure"),
                  let structureAction = structureCommand.action, let content = f.native.contentView else {
                throw Failure(stage: "JSON pointer Structure command")
            }
            try await c.events.perform {
                try need(NSApp.sendAction(structureAction, to: structureCommand.target, from: structureCommand),
                         "Open Structure from the editor menu")
            }
            // The fixture has no document owner to refresh presentation after
            // a new preview viewport appears.
            try await f.presentCurrentSyntax(.jsonc)
            try await wait("JSONC Structure rows are present") {
                UIVerification.viewTree(from: content).contains { ($0 as? EditorStructureOutline)?.numberOfRows ?? 0 > 0 }
            }
            guard let structure = UIVerification.viewTree(from: content).compactMap({ $0 as? EditorStructureOutline }).first else {
                throw Failure(stage: "JSON pointer Structure rows")
            }
            let item = (pointerDocument as NSString).range(of: "true").location
            try await c.events.perform {
                try need(structure.reveal(line: 4, offset: item) && f.native.makeFirstResponder(structure)
                    && f.owner.validateUserInterfaceItem(copy)
                    && NSApp.sendAction(copyAction, to: copy.target, from: copy), "Copy the selected Structure value's pointer")
            }
            try await wait("Structure Copy uses the row instead of the source caret") { clipboard.string(forType: .string) == "/a~1b/0" }
            try need(f.native.makeFirstResponder(f.text) && f.text.selectedRange() == r(found), "Structure Copy moved the source caret")
            try await jump("/a~1b/01")
            try await wait("Noncanonical array index leaves the caret alone") {
                f.native.attachedSheet == nil && f.owner.navigationStatus.contains("does not match")
            }
            try need(f.text.selectedRange() == r(found) && same(f.text.string, pointerDocument)
                && f.edits == 0 && f.text.undoManager?.canUndo == false, "Pointer operations leave the document and Undo unchanged")
        }
        let renameDraft = ##"{"🧭": false, "old" /* keep */: {"old": "value"}, "use":{"$ref":"#/old/old"},}"##
        let renameSource = renameDraft as NSString
        let renameKey = renameSource.range(of: #""old""#)
        await c.check("native-rename-JSON-property-from-the-source", value: try value(renameDraft),
                      selection: r(renameKey.location + 2)) { f in
            try need(UIVerification.menuItem("Edit", "JSON", "Rename JSON Property…")?.isHidden == true,
                     "Plain Text hides the JSON property command")
            f.owner.selectLanguage(.jsonc)
            f.owner.update(displayName: "Generated Property.jsonc", dirty: false, status: "Ready",
                           documentFormat: f.surface.documentFormat, canSave: false, working: false,
                           canReload: false, needsRecovery: false)
            try await f.presentCurrentSyntax(.jsonc)
            guard let command = UIVerification.menuItem("Edit", "JSON", "Rename JSON Property…"),
                  let action = command.action, let undo = f.text.undoManager else {
                throw Failure(stage: "JSON property rename menu")
            }
            try await c.events.perform {
                try need(!command.isHidden && f.owner.validateUserInterfaceItem(command), "Enable Rename in a ready JSONC draft")
                try need(NSApp.sendAction(action, to: command.target, from: command), "Open Rename from the source caret")
            }
            try await wait("JSON property rename field") { f.native.attachedSheet?.isKeyWindow == true
                && (f.native.attachedSheet?.firstResponder as? NSTextView)?.isFieldEditor == true }
            guard let sheet = f.native.attachedSheet, let field = sheet.firstResponder as? NSTextView,
                  let content = sheet.contentView, let references = UIVerification.viewTree(from: content)
                    .compactMap({ $0 as? NSButton }).first(where: { $0.title == "Update 1 reference in this draft" }) else {
                throw Failure(stage: "JSON property rename sheet")
            }
            try need(references.state == .off, "Updating references requires a choice")
            try await c.events.perform {
                references.state = .on
                field.insertText("new/🧭", replacementRange: NSRange(location: 0, length: field.string.utf16.count))
                sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet))
            }
            let expected = renameSource.replacingCharacters(in: renameKey, with: #""new/🧭""#)
                .replacingOccurrences(of: "#/old/old", with: "#/new~1%F0%9F%A7%AD/old")
            try await wait("Rename updates the exact draft property") {
                f.native.attachedSheet == nil && same(f.text.string, expected)
            }
            try need(f.edits == 1 && undo.canUndo, "Rename preserves comments, nested names and one Undo")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, renameDraft) && !undo.canUndo && undo.canRedo, "Undo restores the exact source")
        }
        let schemaReferences = """
        {
          // Generated local anchor.
          "$defs": {"name🧭": {"$anchor": "name", "type": "string"}},
          "properties": {"label": {"$ref": "#name"}}
        }
        """
        let schemaText = schemaReferences as NSString
        let originalReference = r(schemaText.range(of: "#name").location + 1)
        let schemaTarget = r(schemaText.range(of: #"{"$anchor""#).location)
        await c.check("native-F12-follows-a-local-schema-reference", value: try value(schemaReferences), selection: originalReference) { f in
            f.owner.selectLanguage(.jsonc)
            try await f.presentCurrentSyntax(.jsonc)
            guard let previous = f.owner.discoverableCommands().first(where: { $0.0.title == "Previous Text Location" })?.0,
                  let back = previous.action else { throw Failure(stage: "schema-reference-back") }
            try await c.events.perform {
                let key = UIVerification.key(String(UnicodeScalar(NSF12FunctionKey)!), code: 111, flags: [], window: f.native)
                try need(NSApp.mainMenu?.performKeyEquivalent(with: key) == true, "Schema reference follows the normal F12 shortcut")
            }
            try await wait("F12 reaches the exact local schema rule") {
                f.text.selectedRange() == schemaTarget && f.native.attachedSheet == nil
            }
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(previous) && NSApp.sendAction(back, to: f.owner, from: previous),
                    "Previous Text Location returns to the schema reference")
            }
            try need(f.text.selectedRange() == originalReference && same(f.text.string, schemaReferences)
                && f.edits == 0 && f.text.undoManager?.canUndo == false, "The reference jump keeps the draft and Undo history")
        }
        let foldDraft = "{\n  \"items\": [\n    \"Hidden 🧭\"\n  ],\n  \"visible\": true\n}"
        await c.check("native-code-folding-retains-text-and-reveals-Find", value: try value(foldDraft), selection: r(0)) { f in
            f.owner.selectLanguage(.json)
            let generation = f.surface.generation
            try await f.presentCurrentSyntax(.json)
            guard let layout = f.text.layoutManager, let container = f.text.textContainer,
                  let fold = UIVerification.menuItem("View", "Code Folding", "Fold Block"), let action = fold.action else {
                throw Failure(stage: "native-fold-menu-or-syntax")
            }
            func lineY(_ offset: Int) -> CGFloat {
                layout.ensureLayout(for: container)
                return layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: offset), effectiveRange: nil).minY
            }
            let source = foldDraft as NSString
            let target = source.range(of: "visible").location
            let before = lineY(target)
            try need(f.surface.canFoldLine(1) && f.surface.canFoldLine(2) && !f.surface.canFoldLine(3)
                && f.owner.validateUserInterfaceItem(fold), "fold-has-native-menu-and-only-multiline-brackets")
            try await c.events.perform { try need(NSApp.sendAction(action, to: fold.target, from: fold), "menu-fold-dispatch") }
            let folded = lineY(target)
            try need(folded < before && f.surface.isCodeFolded(on: 1) && same(f.text.string, foldDraft),
                "fold-reduces-layout-with-original-buffer")
            let closing = layout.glyphRange(forCharacterRange: r(source.length - 1, 1), actualCharacterRange: nil)
            try need(lineY(source.length - 1) > lineY(0)
                && layout.boundingRect(forGlyphRange: closing, in: container).maxX < 32,
                "fold-keeps-the-closing-delimiter-visible-near-its-original-indent")
            let entireDocument = r(0, source.length)
            f.text.setSelectedRange(entireDocument)
            try need(f.text.selectedRange() == entireDocument && f.surface.hasFoldedCode
                && f.surface.generation == generation && f.edits == 0 && f.text.undoManager?.canUndo == false,
                "fold-retains-whole-source-selection-and-does-not-dirty-or-add-Undo")
            f.text.setSelectedRange(r(0))
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-code-folding.png"))
            }
            let find = f.surface.find
            find.bar.query.stringValue = "Hidden 🧭"
            find.perform(.showFindInterface)
            try await wait("Find indexes the complete folded source") { find.matchCount == 1 }
            find.perform(.nextMatch)
            try need(f.text.selectedRange() == source.range(of: "Hidden 🧭") && !f.surface.hasFoldedCode
                && lineY(target) == before && same(f.text.string, foldDraft) && f.edits == 0, "Find-expands-hidden-match")
        }
        let headings = "# Guide 🧭\nIntroduction\n## Steps\nOne detail\n# Next\nOutside"
        await c.check("native-Markdown-fold-keeps-the-heading-and-next-section", value: try value(headings), selection: r(0)) { f in
            f.owner.selectLanguage(.markdown)
            try await f.presentCurrentSyntax(.markdown)
            guard let layout = f.text.layoutManager, let container = f.text.textContainer else {
                throw Failure(stage: "Markdown native text layout")
            }
            let text = headings as NSString
            let following = text.range(of: "# Next").location
            func followingY() -> CGFloat {
                layout.ensureLayout(for: container)
                return layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: following), effectiveRange: nil).minY
            }
            let before = followingY()
            try need(f.surface.canFoldLine(1) && f.surface.canFoldLine(3)
                && f.surface.toggleCodeFold(on: 1) && followingY() < before, "Nested Markdown heading ranges fold in the real layout")
            try need(f.text.foldedOpenings == [text.range(of: "🧭")] && same(f.text.string, headings) && f.edits == 0,
                "Markdown fold preserves the complete final heading glyph and original text")
            f.surface.revealAllCodeBlocks()
            try need(followingY() == before && f.text.undoManager?.canUndo == false, "Markdown unfold restores layout without Undo")
            guard let bulk = UIVerification.menuItem("View", "Code Folding", "Fold Top-Level Blocks"),
                  let bulkAction = bulk.action else { throw Failure(stage: "fold-top-level-command") }
            try await c.events.perform {
                try need(f.surface.toggleCodeFold(on: 3), "fold-top-level-respects-existing-nested-fold")
                f.text.setSelectedRange(text.range(of: "Introduction"))
                try need(f.owner.validateUserInterfaceItem(bulk)
                    && NSApp.sendAction(bulkAction, to: bulk.target, from: bulk), "fold-top-level-native-action")
            }
            try need(f.surface.isCodeFolded(on: 1) && f.surface.isCodeFolded(on: 3) && f.surface.isCodeFolded(on: 5)
                && f.text.foldedOpenings.count == 2 && f.text.selectedRange() == r(text.range(of: "🧭").location)
                && !f.owner.validateUserInterfaceItem(bulk) && same(f.text.string, headings) && f.edits == 0,
                "folds-only-the-top-level-layout-and-keeps-caret-visible")
            let find = f.surface.find
            find.bar.query.stringValue = "Introduction"
            find.perform(.showFindInterface)
            try await wait("Find sees the body of a top-level fold") { find.matchCount == 1 }
            find.perform(.nextMatch)
            try need(!f.surface.isCodeFolded(on: 1) && f.surface.isCodeFolded(on: 3) && f.surface.isCodeFolded(on: 5)
                && f.text.selectedRange() == text.range(of: "Introduction") && f.text.undoManager?.canUndo == false,
                "Find-reveals-only-the-top-level-block-containing-the-match")
        }
        let fencedMarkdown = """
        # Guide
        ````swift
        let sample = "Generated 🧭"
        ```
        # Still inside the code block
        ````
        ~~~text
        Only this body collapses
        ~~~~
        ~~~
        Unfinished block
        """
        await c.check("native-Markdown-fences-fold-only-complete-code-blocks", value: try value(fencedMarkdown), selection: r(0)) { f in
            f.owner.selectLanguage(.markdown)
            try await f.presentCurrentSyntax(.markdown)
            guard let layout = f.text.layoutManager, let container = f.text.textContainer else {
                throw Failure(stage: "Markdown code block layout")
            }
            let source = fencedMarkdown as NSString
            let closing = source.range(of: "\n````\n").location + 1
            func lineY(at offset: Int) -> CGFloat {
                layout.ensureLayout(for: container)
                return layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: offset), effectiveRange: nil).minY
            }
            let priorClosingY = lineY(at: closing)
            try need(f.surface.outlinePresentation?.value.entries.map(\.title) == ["Guide"]
                && f.surface.canFoldLine(2) && f.surface.canFoldLine(7) && !f.surface.canFoldLine(10),
                "Markdown folds follow the lexer's complete backtick and tilde delimiters")
            try need(f.surface.toggleCodeFold(on: 2) && f.surface.toggleCodeFold(on: 7)
                && lineY(at: closing) < priorClosingY
                && lineY(at: closing) > lineY(at: source.range(of: "````swift").location),
                "Markdown folds keep the opener and closer visible")
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-markdown-folding.png"))
            }
            let find = f.surface.find
            find.bar.query.stringValue = "Generated 🧭"
            find.perform(.showFindInterface)
            try await wait("Find includes folded Markdown code") { find.matchCount == 1 }
            find.perform(.nextMatch)
            try need(f.text.selectedRange() == source.range(of: "Generated 🧭") && !f.surface.isCodeFolded(on: 2)
                && f.surface.isCodeFolded(on: 7) && same(f.text.string, fencedMarkdown)
                && f.edits == 0 && f.text.undoManager?.canUndo == false,
                "Find reveals only its code block and folding preserves the draft and Undo")
        }
        let yaml = """
        ---
        jobs:
          build:
            steps:
            - runner: "local"
              note: sample
            - script: |2-
                # literal: 🧭
                echo generated
        # Outside the block
        next: true
        ...
        ---
        metadata:
          summary: ready
        """
        let yamlText = yaml as NSString
        await c.check("native-YAML-folds-blocks-and-scopes-without-hiding-siblings", value: try value(yaml), selection: r(0)) { f in
            f.owner.selectLanguage(.yaml)
            try await f.presentCurrentSyntax(.yaml)
            guard let outline = f.surface.outlinePresentation?.value, let lines = f.surface.lineIndex,
                  let layout = f.text.layoutManager, let container = f.text.textContainer,
                  let ruler = f.surface.scrollView.verticalRulerView else {
                throw Failure(stage: "YAML native outline and text layout")
            }
            try need(outline.scopes.map(\.entry.title) == ["jobs", "build", "steps", "script", "metadata"]
                && outline.scrolledScopes(at: lines.starts[4], onLine: 5).map(\.title) == ["build", "steps"]
                && outline.scrolledScopes(at: lines.starts[7], onLine: 8).map(\.title) == ["steps", "script"]
                && outline.scrolledScopes(at: lines.starts[9], onLine: 10).isEmpty,
                "YAML scopes cover an indentless sequence and literal body, and end before the outside comment")
            let outside = yamlText.range(of: "# Outside").location
            let sibling = yamlText.range(of: "next:").location
            func lineRect(_ offset: Int) -> NSRect {
                layout.ensureLayout(for: container)
                return layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: offset), effectiveRange: nil)
            }
            let script = lineRect(yamlText.range(of: "script:").location)
            let before = lineRect(outside).minY
            let markerY = ruler.convert(.init(x: 0, y: script.midY + f.text.textContainerInset.height), from: f.text).y
            let clickAt = ruler.convert(.init(x: 7, y: markerY), to: nil)
            guard let click = NSEvent.mouseEvent(with: .leftMouseDown, location: clickAt, modifierFlags: [],
                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: f.native.windowNumber,
                  context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { throw Failure(stage: "YAML fold click") }
            try await c.events.perform { ruler.mouseDown(with: click) }
            try need(f.surface.canFoldLine(4) && lineRect(outside).minY < before
                && lineRect(sibling).minY > lineRect(outside).minY && f.surface.isCodeFolded(on: 7),
                "YAML scalar folds from the native gutter click")
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-yaml-fold.png"))
            }
            let find = f.surface.find
            find.bar.query.stringValue = "literal: 🧭"
            find.perform(.showFindInterface)
            try await wait("YAML folded content remains searchable") { find.matchCount == 1 }
            find.perform(.nextMatch)
            try need(f.text.selectedRange() == yamlText.range(of: "literal: 🧭") && !f.surface.hasFoldedCode
                && same(f.text.string, yaml) && f.edits == 0 && f.text.undoManager?.canUndo == false,
                "Find opens the YAML fold without editing the document")
        }
        let aliases = yamlReferenceFixture
        let aliasSource = aliases as NSString
        await c.check("native-YAML-aliases-respect-redefinition-and-documents", value: try value(aliases),
                      selection: r(aliasSource.range(of: "&defaults").location + 1)) { f in
            f.owner.selectLanguage(.plain)
            guard let item = UIVerification.menuItem("Go", "Find YAML Aliases…"), item.isHidden else {
                throw Failure(stage: "YAML-only navigation stays hidden for Plain Text")
            }
            f.owner.selectLanguage(.yaml)
            try await f.presentCurrentSyntax(.yaml)
            let first = f.surface.yamlAliasQuery()?.results(cancelled: { false })
            try need(!item.isHidden && f.owner.validateUserInterfaceItem(item) && !f.surface.canFollowYAMLAlias
                && first?.matches.map(\.line) == [3, 7] && first?.overflow == false,
                "The first anchor's aliases exclude scalar text, later definitions and other documents")
            let third = aliasSource.range(of: "third: *defaults").location + "third: ".utf16.count
            f.text.setSelectedRange(r(third))
            try need(f.surface.canFollowYAMLAlias && f.surface.yamlAliasQuery()?.results(cancelled: { false })?.matches.map(\.line) == [9],
                "Selecting an alias resolves its most recent anchor")
            let firstAnchor = aliasSource.range(of: "&defaults").location
            guard let action = item.action else { throw Failure(stage: "YAML aliases native action") }
            try await c.events.perform {
                f.text.setSelectedRange(r(firstAnchor + 1))
                try need(f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(item),
                         "YAML alias command is available from the anchor")
                try need(NSApp.sendAction(action, to: item.target, from: item), "Go opens the YAML aliases picker")
            }
            try await wait("visible YAML aliases picker") { f.native.attachedSheet?.title == "YAML Aliases" }
            guard let sheet = f.native.attachedSheet, sheet.title == "YAML Aliases" else {
                throw Failure(stage: "YAML aliases picker title")
            }
            let expected = aliasSource.range(of: "[*defaults]").location + 1
            try await c.events.perform {
                sheet.sendEvent(UIVerification.key("\u{f701}", code: 125, flags: [], window: sheet))
                sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet))
            }
            try await wait("chosen YAML alias source") { f.native.attachedSheet == nil && f.text.selectedRange() == r(expected, 0) }
            try need(same(f.text.string, aliases) && f.edits == 0 && f.text.undoManager?.canUndo == false,
                "Finding YAML aliases leaves source and Undo intact")
        }
        let swiftCall = """
        func combine(_ first: String, with second: String) -> String { first + second }
        let value = combine("One, two", with: " three")
        """
        let goCall = "package sample\nfunc gather(name string, parts ...string) {}\nfunc run() { gather(\"file\", \"one\", ) }\n"
        let rustCall = """
        // Local declaration
        fn show_pair((a, b): (u32, u32), label: &str) {}
        fn run() { show_pair((1, 2), "draft"); }
        """
        let rubyCall = """
        def ship(name, retries: 1, region: "east")
          [name, retries, region]
        end
        ship("draft, one", region: "west")
        """
        let parameterCases: [(TextSyntaxLanguage, source: String, beforeCaret: String, declaration: String)] = [
            (.swift, swiftCall, #"with: " three""#, "func combine"),
            (.go, goCall, #""one", "#, "func gather"),
            (.rust, rustCall, "(1, 2), ", "fn show_pair"),
            (.ruby, rubyCall, #"region: "west""#, "def ship"),
        ]
        for (language, text, beforeCaret, declaration) in parameterCases {
            let source = text as NSString
            let selection = r(NSMaxRange(source.range(of: beforeCaret)))
            let start = source.range(of: declaration).location
            let title = "\(language.title) Call Parameters"
            await c.check("native-\(language.title)-call-parameters-jump-to-the-declaration", value: try value(text),
                          selection: selection) { fixture in
                fixture.owner.selectLanguage(language)
                try await fixture.presentCurrentSyntax(language)
                if language == .ruby {
                    let result = fixture.surface.callParameterQuery()?.matches(cancelled: { false })
                    try need(result?.candidates.first?.parameter == #"region: "east""#,
                        "Ruby uses the written keyword and keeps the comma in the string opaque")
                    let unknown = try lookupCallParameters(text.replacingOccurrences(of: #"region: "west""#, with: #"**settings¦"#),
                        language: .ruby)
                    try need(unknown?.candidates.first != nil && unknown?.candidates.first?.parameter == nil,
                        "Ruby shows the signature with no guessed parameter for a spread")
                    let qualified = try lookupCallParameters(text.replacingOccurrences(of: #"ship("draft, one""#,
                        with: #"client.ship(¦"draft, one""#), language: .ruby)
                    try need(qualified == nil, "A Ruby receiver does not match an unrelated local declaration")
                }
                guard let menu = UIVerification.menuItem("Go", "Show Call Parameters…"), let action = menu.action else {
                    throw Failure(stage: "\(title) menu")
                }
                if language == .swift {
                    let clipboard = NSPasteboard.withUniqueName()
                    fixture.owner.navigationPasteboardForVerification = clipboard
                    defer { fixture.owner.navigationPasteboardForVerification = nil; clipboard.releaseGlobally() }
                    guard let expected = fixture.surface.callParameterQuery()?.matches(cancelled: { false })?.candidates.first?.signature else {
                        throw Failure(stage: "Missing checked Swift signature")
                    }
                    @MainActor func openCopyButton() async throws -> NSButton {
                        try await c.events.perform {
                            try need(fixture.native.makeFirstResponder(fixture.text) && NSApp.sendAction(action, to: menu.target, from: menu),
                                "Open the checked signature picker")
                        }
                        try await wait("Signature picker is visible") { fixture.native.attachedSheet?.title == title }
                        guard let view = fixture.native.attachedSheet?.contentView,
                              let button = UIVerification.viewTree(from: view).compactMap({ $0 as? NSButton })
                                .first(where: { $0.title == "Copy Signature" }) else {
                            throw Failure(stage: "Copy Signature button")
                        }
                        return button
                    }
                    let copy = try await openCopyButton()
                    try await c.events.perform { copy.performClick(nil) }
                    try await wait("Copy the checked signature") { clipboard.string(forType: .string) == expected }
                    try need(fixture.text.selectedRange() == selection, "Copying a signature changed the editor selection")
                    let stale = try await openCopyButton()
                    clipboard.clearContents()
                    try need(clipboard.setString("newer generated copy", forType: .string), "Replace the generated clipboard first")
                    try await c.events.perform { stale.performClick(nil) }
                    try await wait("Keep the newer clipboard") { fixture.owner.navigationStatus.contains("clipboard changed") }
                    try need(clipboard.string(forType: .string) == "newer generated copy"
                        && fixture.text.selectedRange() == selection, "Copy Signature used an old clipboard or moved the caret")
                }
                try await c.events.perform {
                    try need(fixture.native.makeFirstResponder(fixture.text) && fixture.owner.validateUserInterfaceItem(menu)
                        && NSApp.sendAction(action, to: menu.target, from: menu), "Open the \(title) picker")
                }
                try await wait("\(title) picker is visible") { fixture.native.attachedSheet?.title == title }
                guard let sheet = fixture.native.attachedSheet else { throw Failure(stage: "\(title) sheet disappeared") }
                try await c.events.perform { sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet)) }
                try await wait("\(title) picker opens declaration") {
                    fixture.native.attachedSheet == nil && fixture.text.selectedRange() == r(start)
                }
                try need(same(fixture.text.string, text) && fixture.edits == 0 && fixture.text.undoManager?.canUndo == false,
                    "Viewing call parameters preserves text and Undo")
            }
        }
        let callTemplateSource = "func deliver(_ title: String, retry limit: Int = 1, to path: String) {}\nlet sent = deliver()"
        let argumentStart = NSMaxRange((callTemplateSource as NSString).range(of: "let sent = deliver("))
        await c.check("native-Swift-fill-arguments-uses-tab-stops-and-one-undo", value: try value(callTemplateSource),
                      selection: r(argumentStart)) { f in
            f.owner.update(displayName: "Swift Call", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                canSave: false, working: false, canReload: false, needsRecovery: false)
            f.owner.selectLanguage(.swift)
            try await f.presentCurrentSyntax(.swift)
            guard let menu = UIVerification.menuItem("Edit", "Fill Swift Call Arguments…"), let action = menu.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "Swift argument template menu") }
            let inserted = "let sent = deliver(<#title#>, to: <#path#>)"
            let field = "<#title#>"
            @MainActor func insert() async throws {
                try await c.events.perform {
                    try need(f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(menu)
                        && NSApp.sendAction(action, to: menu.target, from: menu), "Open the Swift argument template")
                }
                try await wait("Current Swift signature in the picker") { f.native.attachedSheet?.title == "Fill Swift Call Arguments" }
                guard let sheet = f.native.attachedSheet else { throw Failure(stage: "Swift argument picker disappeared") }
                try await c.events.perform { sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet)) }
                try await wait("First Swift argument was selected") {
                    f.native.attachedSheet == nil && f.text.string.hasSuffix(inserted)
                        && f.text.selectedRange() == r(argumentStart, field.utf16.count)
                }
            }
            try await insert()
            try need(f.edits == 1 && undo.undoActionName == "Fill Swift Call Arguments", "Insertion owns one normal text Undo")
            try await c.events.perform { undo.undo() }
            try await wait("One Undo restores the empty call") { same(f.text.string, callTemplateSource) && f.edits == 2 }
            f.text.setSelectedRange(r(argumentStart))
            try await f.presentCurrentSyntax(.swift)
            try await insert()
            let first = #""Atlas 🧭""#
            try await c.events.perform {
                f.text.insertText(first, replacementRange: r(NSNotFound))
                f.native.sendEvent(UIVerification.key("\t", code: 48, flags: [], window: f.native))
            }
            try need(f.text.selectedRange() == (f.text.string as NSString).range(of: "<#path#>"), "Tab moves to the shifted second field")
            try await c.events.perform {
                f.native.sendEvent(UIVerification.key("\u{19}", code: 48, flags: .shift, window: f.native))
            }
            try need(f.text.selectedRange() == r(argumentStart, first.utf16.count), "Shift-Tab selects the edited first field")
        }
        let pythonCall = "class Sender:\n    def deliver(self, title, /, path, *, urgent, retries=2):\n        pass\n    def publish(self):\n        self.deliver()"
        let rubyTemplate = "def ship(file, retries = 1, urgent:, region: \"east\")\n  file\nend\nship()"
        let rubyStart = NSMaxRange((rubyTemplate as NSString).range(of: "ship()", options: .backwards)) - 1
        await c.check("native-Ruby-fill-arguments-uses-tab-stops-and-one-undo", value: try value(rubyTemplate),
                      selection: r(rubyStart)) { f in
            f.owner.update(displayName: "Ruby Call", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                canSave: false, working: false, canReload: false, needsRecovery: false)
            f.owner.selectLanguage(.ruby)
            try await f.presentCurrentSyntax(.ruby)
            let candidate = f.surface.callParameterQuery()?.matches(includeArgumentTemplates: true, cancelled: { false })?.candidates.first
            try need(candidate?.argumentTemplate != nil, "The checked local Ruby signature has an argument template")
            for marked in ["class Ship\ndef ship(file)\n  file\nend\nship(¦)\nend",
                           "def ship(file) = file\nship(¦)", "def ship(*args)\n  args\nend\nship(¦)",
                           "def ship(file)\n  if file\nend\nship(¦)",
                           "def ship(file)\n  file\nend\nundef ship\nship(¦)"] {
                try need(try lookupCallParameters(marked, language: .ruby, includesArgumentTemplates: true)?.candidates.isEmpty != false,
                    "Ruby does not infer placeholders from nested, forwarded, endless, or rebound methods")
            }
            guard let menu = UIVerification.menuItem("Edit", "Fill Ruby Call Arguments…"), let action = menu.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "Ruby argument template menu") }
            try await c.events.perform {
                try need(f.native.makeFirstResponder(f.text), "Focus the Ruby draft")
                try need(f.owner.validateUserInterfaceItem(menu), "Enable Fill Ruby Call Arguments")
                try need(NSApp.sendAction(action, to: menu.target, from: menu), "Open the checked Ruby argument template")
            }
            try await wait("Current Ruby signature in the picker") { f.native.attachedSheet?.title == "Fill Ruby Call Arguments" }
            guard let sheet = f.native.attachedSheet else { throw Failure(stage: "Ruby argument picker disappeared") }
            try await c.events.perform { sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet)) }
            try await wait("Insert the Ruby positional and required keyword placeholders") {
                f.native.attachedSheet == nil && f.text.string.hasSuffix("ship(<#file#>, urgent: <#urgent#>)")
                    && f.text.selectedRange() == r(rubyStart, "<#file#>".utf16.count)
            }
            try await c.events.perform { f.native.sendEvent(UIVerification.key("\t", code: 48, flags: [], window: f.native)) }
            try need(f.text.selectedRange() == (f.text.string as NSString).range(of: "<#urgent#>") && f.edits == 1,
                "Tab moves to the required Ruby keyword value")
            try await c.events.perform { undo.undo() }
            try await wait("One Undo restores the empty Ruby call") { same(f.text.string, rubyTemplate) && f.edits == 2 }
        }
        let pythonConstructor = "class Sender:\n    def __init__(self, title, /, path, *, urgent, retries=2):\n        pass\n\nsender = Sender()"
        let pythonFactory = "class Sender:\n    @classmethod\n    def prepare(cls, title, /, path, *, urgent, retries=2):\n        pass\n\nsender = Sender.prepare()"
        let pythonStaticMethod = pythonFactory.replacingOccurrences(of: "@classmethod", with: "@staticmethod")
            .replacingOccurrences(of: "prepare(cls, ", with: "prepare(")
        let pythonCases = [
            ("native-Python-fill-arguments-uses-tab-stops-and-one-undo", pythonCall, "deliver"),
            ("native-Python-constructor-arguments", pythonConstructor, "Sender"),
            ("native-Python-class-method-arguments", pythonFactory, "prepare"),
            ("native-Python-static-method-arguments", pythonStaticMethod, "prepare")
        ]
        for (check, draft, name) in pythonCases {
            let pythonStart = NSMaxRange((draft as NSString).range(of: name + "()", options: .backwards)) - 1
            await c.check(check, value: try value(draft), selection: r(pythonStart)) { f in
                f.owner.update(displayName: "Python Call", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                    canSave: false, working: false, canReload: false, needsRecovery: false)
                f.owner.selectLanguage(.python)
                try await f.presentCurrentSyntax(.python)
                guard let menu = UIVerification.menuItem("Edit", "Fill Python Call Arguments…"), let action = menu.action,
                      let undo = f.text.undoManager else { throw Failure(stage: "Python argument template menu") }
                try await c.events.perform {
                    try need(f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(menu)
                        && NSApp.sendAction(action, to: menu.target, from: menu), "Open the Python argument template")
                }
                try await wait("Checked Python signature") { f.native.attachedSheet?.title == "Fill Python Call Arguments" }
                guard let sheet = f.native.attachedSheet else { throw Failure(stage: "Python argument picker disappeared") }
                try await c.events.perform { sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet)) }
                try await wait("Select the first Python argument") {
                    f.native.attachedSheet == nil && f.text.string.hasSuffix(name + "(<#title#>, path=<#path#>, urgent=<#urgent#>)")
                        && f.text.selectedRange() == r(pythonStart, "<#title#>".utf16.count)
                }
                try need(f.edits == 1 && undo.undoActionName == "Fill Python Call Arguments", "Python placeholders use one text Undo")
                try await c.events.perform { f.native.sendEvent(UIVerification.key("\t", code: 48, flags: [], window: f.native)) }
                try need(f.text.selectedRange() == (f.text.string as NSString).range(of: "<#path#>"), "Tab selects the next Python value")
                try await c.events.perform { undo.undo() }
                try await wait("Undo the Python insertion") { same(f.text.string, draft) && f.edits == 2 }
            }
        }
        let phpCall = "<?php\nfunction deliver(?string &$title, int|string $path, bool $quiet = true, string ...$more) {}\nDELIVER();"
        let phpStart = NSMaxRange((phpCall as NSString).range(of: "DELIVER("))
        await c.check("native-PHP-fill-arguments-uses-tab-stops-and-one-undo", value: try value(phpCall), selection: r(phpStart)) { f in
            f.owner.update(displayName: "PHP Call", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                canSave: false, working: false, canReload: false, needsRecovery: false)
            f.owner.selectLanguage(.php)
            try await f.presentCurrentSyntax(.php)
            guard let menu = UIVerification.menuItem("Edit", "Fill PHP Call Arguments…"), let action = menu.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "PHP argument template menu") }
            try await c.events.perform {
                try need(f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(menu)
                    && NSApp.sendAction(action, to: menu.target, from: menu), "Open the PHP argument template")
            }
            try await wait("Checked PHP signature") { f.native.attachedSheet?.title == "Fill PHP Call Arguments" }
            guard let sheet = f.native.attachedSheet else { throw Failure(stage: "PHP argument picker disappeared") }
            try await c.events.perform { sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet)) }
            try await wait("Select the first PHP argument") {
                f.native.attachedSheet == nil && f.text.string.hasSuffix("DELIVER(<#$title#>, <#$path#>);")
                    && f.text.selectedRange() == r(phpStart, "<#$title#>".utf16.count)
            }
            try need(f.edits == 1 && undo.undoActionName == "Fill PHP Call Arguments", "PHP insertion uses one text Undo")
            try await c.events.perform { f.native.sendEvent(UIVerification.key("\t", code: 48, flags: [], window: f.native)) }
            try need(f.text.selectedRange() == (f.text.string as NSString).range(of: "<#$path#>"), "Tab selects the next PHP argument")
            try await c.events.perform { undo.undo() }
            try await wait("Undo the PHP insertion") { same(f.text.string, phpCall) && f.edits == 2 }
        }
        let typescriptCall = "function read(this: Store, path: string, count: number, style?: string) {}\nread()"
        let typescriptStart = NSMaxRange((typescriptCall as NSString).range(of: "read()", options: .backwards)) - 1
        await c.check("native-TypeScript-fill-arguments-uses-tab-stops-and-one-undo", value: try value(typescriptCall),
                      selection: r(typescriptStart)) { f in
            f.owner.update(displayName: "TypeScript Call", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                canSave: false, working: false, canReload: false, needsRecovery: false)
            f.owner.selectLanguage(.typescript)
            try await f.presentCurrentSyntax(.typescript)
            guard let menu = UIVerification.menuItem("Edit", "Fill TypeScript Call Arguments…"), let action = menu.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "TypeScript argument template menu") }
            try await c.events.perform {
                try need(f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(menu)
                    && NSApp.sendAction(action, to: menu.target, from: menu), "Open the TypeScript argument template")
            }
            try await wait("Checked TypeScript signature") { f.native.attachedSheet?.title == "Fill TypeScript Call Arguments" }
            guard let sheet = f.native.attachedSheet else { throw Failure(stage: "TypeScript argument picker disappeared") }
            try await c.events.perform { sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet)) }
            try await wait("Select the first TypeScript argument") {
                f.native.attachedSheet == nil && f.text.string.hasSuffix("read(<#path#>, <#count#>)")
                    && f.text.selectedRange() == r(typescriptStart, "<#path#>".utf16.count)
            }
            try need(f.edits == 1 && undo.undoActionName == "Fill TypeScript Call Arguments", "Insertion is one text change")
            try await c.events.perform { f.native.sendEvent(UIVerification.key("\t", code: 48, flags: [], window: f.native)) }
            try need(f.text.selectedRange() == (f.text.string as NSString).range(of: "<#count#>"), "Tab selects the next TypeScript value")
            try await c.events.perform { undo.undo() }
            try await wait("Undo the TypeScript insertion") { same(f.text.string, typescriptCall) && f.edits == 2 }
        }
        let callSamples: [(TextSyntaxLanguage, String, String, String, String)] = [
            (.rust, "Rust", "fn transmit(mut label: &str, packet: [u8; 4]) {}\nfn run() { transmit(); }", "transmit", "<#label#>, <#packet#>"),
            (.java, "Java", "class Sample {\n    void transmit(String label, byte[] packet) {}\n    void run() { this.transmit(); }\n}",
                "this.transmit", "<#label#>, <#packet#>"),
            (.kotlin, "Kotlin", "class Example {\n    fun transmit(level: Int = 1, label: String, vararg tags: String, packet: List<Int>) {}\n    fun run() {\n        this.transmit()\n    }\n}",
                "this.transmit", "label = <#label#>, packet = <#packet#>"),
            (.dart, "Dart", "void transmit(String label, {required Map<String, int> packet, bool durable = false}) {}\nvoid run() { transmit(); }",
                "transmit", "<#label#>, packet: <#packet#>"),
            (.csharp, "C#", "class Sample {\n    void Transmit(string label, ref int packet, bool durable = false) {}\n    void Run() { this.Transmit(); }\n}",
                "this.Transmit", "label: <#label#>, packet: ref <#packet#>"),
            (.r, "R", "transmit.file <- function(label, durable = FALSE, ..., packet) { label }\ntransmit.file()",
                "transmit.file", "label = <#label#>, packet = <#packet#>"),
            (.julia, "Julia", "function transmit!(label, durable::Bool = false; packet::Vector{Int})\n    label\nend\ntransmit!()",
                "transmit!", "<#label#>; packet = <#packet#>"),
            (.cpp, "C++", "int transmit(const char *label, int packet[4], bool durable = false) { return packet[0]; }\nint run() { return transmit(); }",
                "transmit", "<#label#>, <#packet#>"),
        ]
        for (language, title, draft, call, arguments) in callSamples {
            let start = NSMaxRange((draft as NSString).range(of: call + "()", options: .backwards)) - 1
            let firstField = (arguments as NSString).range(of: "<#label#>")
            let command = "Fill \(title) Call Arguments"
            let caseName = language == .csharp ? "CSharp" : language == .cpp ? "Cpp" : title
            await c.check("native-\(caseName)-fill-arguments-uses-tab-stops-and-one-undo", value: try value(draft), selection: r(start)) { f in
                f.owner.update(displayName: "\(title) Call", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                    canSave: false, working: false, canReload: false, needsRecovery: false)
                f.owner.selectLanguage(language)
                try await f.presentCurrentSyntax(language)
                guard let menu = UIVerification.menuItem("Edit", command + "…"), let action = menu.action,
                      let undo = f.text.undoManager else { throw Failure(stage: "\(title) argument template menu") }
                try await c.events.perform {
                    try need(f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(menu)
                        && NSApp.sendAction(action, to: menu.target, from: menu), "Open the \(title) argument template")
                }
                try await wait("Checked \(title) signature") { f.native.attachedSheet?.title == command }
                guard let sheet = f.native.attachedSheet else { throw Failure(stage: "\(title) argument picker disappeared") }
                try await c.events.perform { sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet)) }
                try await wait("Select the first \(title) argument") {
                    f.native.attachedSheet == nil && f.text.string.contains(call + "(" + arguments + ")")
                        && f.text.selectedRange() == r(start + firstField.location, firstField.length)
                }
                try need(f.edits == 1 && undo.undoActionName == command, "Argument fields use one text Undo")
                try await c.events.perform { f.native.sendEvent(UIVerification.key("\t", code: 48, flags: [], window: f.native)) }
                try need(f.text.selectedRange() == (f.text.string as NSString).range(of: "<#packet#>"), "Tab selects the next value")
                try await c.events.perform { undo.undo() }
                try await wait("Undo the \(title) insertion") { same(f.text.string, draft) && f.edits == 2 }
            }
        }
        let perl = """
        package Example::Report 1;

        sub describe ($value) {
            my $text = q{sub Fake [only text]};
            return $value // $text;
        }
        """
        let perlHeader = (perl as NSString).range(of: "describe").location
        await c.check("native-perl-outline-fold", value: try value(perl), selection: r(perlHeader)) { f in
            f.owner.selectLanguage(.perl)
            try await f.presentCurrentSyntax(.perl)
            guard let outline = f.surface.outlinePresentation?.value,
                  let item = UIVerification.menuItem("View", "Code Folding", "Fold Block"), let action = item.action else {
                throw Failure(stage: "Perl outline and fold menu")
            }
            try need(outline.entries.map(\.title) == ["Example::Report", "describe"], "Recognize the Perl package and subroutine")
            try need(f.surface.canFoldLine(3), "Offer an editor fold at the Perl subroutine header")
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(item) && NSApp.sendAction(action, to: item.target, from: item),
                    "Use native Fold Block in a Perl subroutine")
            }
            try need(f.surface.isCodeFolded(on: 3) && same(f.text.string, perl) && f.edits == 0,
                "Folding masks the subroutine body without changing the draft")
        }
        let clangDraft = "int café = 1\nint spare;\n"
        await c.check("native-clang-fix-review-and-one-undo", value: try value(clangDraft), selection: r(0)) { f in
            f.owner.update(displayName: "Generated C Draft", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                canSave: false, working: false, canReload: false, needsRecovery: false)
            f.owner.selectLanguage(.c)
            try await f.presentCurrentSyntax(.c)
            guard let item = UIVerification.menuItem("Edit", "Check with Clang (C17)"), let action = item.action,
                  !item.isHidden, let undo = f.text.undoManager else { throw Failure(stage: "Clang syntax command") }
            @MainActor func showFix() async throws -> NSWindow {
                try await c.events.perform {
                    try need(f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(item)
                        && NSApp.sendAction(action, to: item.target, from: item), "Run the checked Clang command")
                }
                try await wait("The compiler fix opens") { f.native.attachedSheet?.title == "Clang C17 Check" }
                guard let sheet = f.native.attachedSheet else { throw Failure(stage: "No compiler fix sheet") }
                return sheet
            }
            let cancelled = try await showFix()
            try await c.events.perform { cancelled.sendEvent(UIVerification.key("\u{1b}", code: 53, flags: [], window: cancelled)) }
            try await wait("Cancel leaves the draft untouched") { f.native.attachedSheet == nil && f.native.isKeyWindow }
            try need(same(f.text.string, clangDraft) && f.edits == 0 && !undo.canUndo, "Cancel creates no edit")

            let reviewed = try await showFix()
            guard let root = reviewed.contentView,
                  let apply = UIVerification.viewTree(from: root).compactMap({ $0 as? NSButton })
                      .first(where: { $0.accessibilityIdentifier() == "editor-apply-compiler-fix" }) else {
                throw Failure(stage: "No Apply Fix button")
            }
            try await c.events.perform { apply.performClick(nil) }
            try await wait("Apply the exact insertion") { same(f.text.string, "int café = 1;\nint spare;\n") }
            try need(f.edits == 1 && undo.undoActionName == "Apply Compiler Fix", "Compiler correction creates one undoable text edit")
            try await c.events.perform { undo.undo() }
            try await wait("One Undo restores the original draft") { same(f.text.string, clangDraft) && !undo.canUndo }
        }
        let severalCompilerIssues = "int first = 1\nint unavailable_value(void) { return missing; }\nint last = 2\n"
        await c.check("native-clang-choose-one-fix", value: try value(severalCompilerIssues), selection: r(0)) { f in
            f.owner.update(displayName: "Generated C Draft", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                canSave: false, working: false, canReload: false, needsRecovery: false)
            f.owner.selectLanguage(.c)
            try await f.presentCurrentSyntax(.c)
            guard let item = UIVerification.menuItem("Edit", "Check with Clang (C17)"), let action = item.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "Clang syntax command for several issues") }
            try await c.events.perform {
                try need(f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(item)
                    && NSApp.sendAction(action, to: item.target, from: item), "Run Clang on the draft")
            }
            try await wait("The compiler issue list opens") { f.native.attachedSheet?.title == "Clang C17 Check" }
            guard let root = f.native.attachedSheet?.contentView else { throw Failure(stage: "No compiler issue list") }
            let controls = UIVerification.viewTree(from: root)
            guard let table = controls.compactMap({ $0 as? NSTableView }).first, table.numberOfRows == 3,
                  let apply = controls.compactMap({ $0 as? NSButton })
                      .first(where: { $0.accessibilityIdentifier() == "editor-apply-compiler-fix" }) else {
                throw Failure(stage: "Missing the three issues or Apply Fix button")
            }
            try await c.events.perform {
                try need(apply.isEnabled, "The first issue has an independent fix")
                table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
                try need(!apply.isEnabled, "The second issue has no proposed edit")
                table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
                try need(apply.isEnabled, "The third issue has an independent fix")
                apply.performClick(nil)
            }
            try await wait("Apply only the selected fix") { same(f.text.string, severalCompilerIssues.dropLast() + ";\n") }
            try need(f.edits == 1 && undo.undoActionName == "Apply Compiler Fix", "Only the selected correction edits the draft")
            try await c.events.perform { undo.undo() }
            try await wait("Undo the selected correction") { same(f.text.string, severalCompilerIssues) && !undo.canUndo }
        }
        let cppStandardDraft = "static_assert(__cplusplus > 202002L);\n"
        await c.check("native-clang-language-standard", value: try value(cppStandardDraft), selection: r(0)) { f in
            f.owner.update(displayName: "Generated C++ Draft", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                canSave: false, working: false, canReload: false, needsRecovery: false)
            f.owner.selectLanguage(.cpp)
            try await f.presentCurrentSyntax(.cpp)
            guard let item = UIVerification.menuItem("Edit", "Check with Clang Using…"), let action = item.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "Clang language standard command") }
            try await c.events.perform {
                try need(f.native.makeFirstResponder(f.text) && !item.isHidden && f.owner.validateUserInterfaceItem(item)
                    && NSApp.sendAction(action, to: item.target, from: item), "Open the Clang language standard selection")
            }
            try await wait("The language standard choice is shown") { f.native.attachedSheet?.title == "Clang Language Standard" }
            guard let sheet = f.native.attachedSheet, let root = sheet.contentView else { throw Failure(stage: "No language standard sheet") }
            let controls = UIVerification.viewTree(from: root)
            guard let table = controls.compactMap({ $0 as? NSTableView }).first, table.numberOfRows == 3, table.selectedRow == 1,
                  let submit = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Check" }) else {
                throw Failure(stage: "Missing C++17, C++20 or C++23 selection")
            }
            try await c.events.perform {
                table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
                submit.performClick(nil)
            }
            try await wait("The explicit C++23 check succeeds") {
                f.native.attachedSheet == nil && f.owner.navigationStatus == "Clang C++23 Check found no syntax issues."
            }
            try need(same(f.text.string, cppStandardDraft) && f.edits == 0 && !undo.canUndo, "Checking a language standard leaves the draft and Undo intact")
        }
        let pythonGrammarDraft = "value = 1\nresult = f\"{value=}\"\n"
        await c.check("native-python-grammar-version", value: try value(pythonGrammarDraft), selection: r(0)) { f in
            f.owner.selectLanguage(.python)
            try await f.presentCurrentSyntax(.python)
            guard let item = UIVerification.menuItem("Edit", "Check with Python Using…"), let action = item.action else {
                throw Failure(stage: "Python grammar command")
            }
            @MainActor func choose(_ row: Int) async throws {
                try await c.events.perform {
                    try need(!item.isHidden && f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(item)
                        && NSApp.sendAction(action, to: item.target, from: item), "Open the Python grammar choice")
                }
                try await wait("Python grammar page") { f.native.attachedSheet?.title == "Python Grammar Version" }
                guard let content = f.native.attachedSheet?.contentView else { throw Failure(stage: "Python grammar page") }
                let controls = UIVerification.viewTree(from: content)
                guard let table = controls.compactMap({ $0 as? NSTableView }).first, table.numberOfRows == 8,
                      let check = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Check" }) else {
                    throw Failure(stage: "Python 3.7 through 3.14 choices")
                }
                try await c.events.perform {
                    table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    check.performClick(nil)
                }
            }
            try await choose(0)
            try await wait("Python 3.7 points at the f-string syntax") {
                f.native.attachedSheet == nil && f.surface.visibleDiagnostics.issues.first?.line == 2
            }
            try await choose(1)
            try await wait("Python 3.8 admits the same draft") {
                f.native.attachedSheet == nil && f.surface.visibleDiagnostics.issues.isEmpty
                    && f.owner.navigationStatus == "Python 3.8 Grammar Check found no syntax issues."
            }
            try need(same(f.text.string, pythonGrammarDraft) && f.edits == 0 && f.text.undoManager?.canUndo == false,
                "Grammar checks leave the draft and Undo untouched")
        }
        let swiftModeDraft = "import GeneratedUnavailableModule\nlet expression = /a{2,3}/\n"
        await c.check("native-swift-language-mode", value: try value(swiftModeDraft), selection: r(0)) { f in
            f.owner.selectLanguage(.swift)
            try await f.presentCurrentSyntax(.swift)
            guard let menu = UIVerification.menuItem("Edit", "Check with Swift Using…"), let action = menu.action else {
                throw Failure(stage: "Swift language mode command")
            }
            @MainActor func choose(_ row: Int) async throws {
                try await c.events.perform {
                    try need(!menu.isHidden && f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(menu)
                        && NSApp.sendAction(action, to: menu.target, from: menu), "Open the Swift language mode choice")
                }
                try await wait("Swift language mode") { f.native.attachedSheet?.title == "Swift Language Mode" }
                guard let content = f.native.attachedSheet?.contentView else { throw Failure(stage: "Swift mode controls") }
                let views = UIVerification.viewTree(from: content)
                guard let table = views.compactMap({ $0 as? NSTableView }).first, table.numberOfRows == 2,
                      let check = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Check" }) else {
                    throw Failure(stage: "Swift 5 and Swift 6 choices")
                }
                try await c.events.perform {
                    table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    check.performClick(nil)
                }
            }
            try await choose(0)
            try await wait("Swift 5 reports the bare regex syntax") {
                f.native.attachedSheet?.title == "Swift 5 Parse Check" && f.surface.visibleDiagnostics.issues.first?.line == 2
            }
            guard let issues = f.native.attachedSheet else { throw Failure(stage: "Swift 5 issue review") }
            try await c.events.perform { issues.sendEvent(UIVerification.key("\u{1b}", code: 53, flags: [], window: issues)) }
            try await wait("The issue review closes") { f.native.attachedSheet == nil && f.native.isKeyWindow }
            try await choose(1)
            try await wait("Swift 6 accepts the same draft without loading its import") {
                f.native.attachedSheet == nil && f.surface.visibleDiagnostics.issues.isEmpty
                    && f.owner.navigationStatus == "Swift 6 Parse Check found no syntax issues."
            }
            try need(same(f.text.string, swiftModeDraft) && f.edits == 0 && f.text.undoManager?.canUndo == false,
                "Selecting a language mode leaves the Swift draft and Undo untouched")
        }
        let swiftDraft = "import Zebra\nimport Alpha\n\nstruct Sample{\nlet label:String=\"café 🧭\"\n}\n"
        let swiftFormatted = "import Zebra\nimport Alpha\n\nstruct Sample {\n\tlet label: String = \"café 🧭\"\n}\n"
        await c.check("native-swift-format-draft-and-one-undo", value: try value(swiftDraft), selection: r(0)) { f in
            let invalid = await LocalEditorDraftFormatter.swift.format("let x = )\n", tabWidth: 4, insertingTabs: false)
            try need(invalid == .invalidSyntax, "The installed formatter refuses invalid source")
            f.owner.update(displayName: "Generated Swift Draft", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                canSave: false, working: false, canReload: false, needsRecovery: false)
            f.owner.selectLanguage(.swift)
            f.surface.chooseIndentation(.tabs)
            try await f.presentCurrentSyntax(.swift)
            guard let item = UIVerification.menuItem("Edit", "Format Swift Draft"), let action = item.action,
                  let undo = f.text.undoManager, let content = f.native.contentView,
                  UIVerification.viewTree(from: content).contains(where: {
                      $0.accessibilityIdentifier() == "editor-format-swift" && !$0.isHiddenOrHasHiddenAncestor
                  }) else { throw Failure(stage: "Swift formatter menu and toolbar") }
            try await c.events.perform {
                try need(f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(item)
                    && NSApp.sendAction(action, to: item.target, from: item), "Run Format Swift Draft")
            }
            try await wait("Swift uses tab indentation and keeps import order and exact text literals") { same(f.text.string, swiftFormatted) }
            try need(f.edits == 1 && undo.undoActionName == "Format Swift Draft", "Formatting uses one native Undo")
            try await c.events.perform { undo.undo() }
            try await wait("Undo restores the exact Swift draft") { same(f.text.string, swiftDraft) && !undo.canUndo }
        }
        let cDraft = "#include \"Zeta.h\"\n#include \"Alpha.h\"\nint main(){\nconst char *label=\"café 🧭\";\nreturn 0;\n}\n"
        let cFormatted = "#include \"Zeta.h\"\n#include \"Alpha.h\"\nint main() {\n\tconst char *label = \"café 🧭\";\n\treturn 0;\n}\n"
        await c.check("native-clang-format-draft-and-one-undo", value: try value(cDraft), selection: r(0)) { f in
            f.owner.update(displayName: "Generated C Draft", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                canSave: false, working: false, canReload: false, needsRecovery: false)
            f.owner.selectLanguage(.c)
            f.surface.chooseIndentation(.tabs)
            try await f.presentCurrentSyntax(.c)
            guard let item = UIVerification.menuItem("Edit", "Format C Draft"), let action = item.action,
                  let undo = f.text.undoManager, let content = f.native.contentView,
                  UIVerification.viewTree(from: content).contains(where: {
                      $0.accessibilityIdentifier() == "editor-format-c" && !$0.isHiddenOrHasHiddenAncestor
                  }) else { throw Failure(stage: "Clang formatter menu and toolbar") }
            try await c.events.perform {
                try need(f.native.makeFirstResponder(f.text) && f.owner.validateUserInterfaceItem(item)
                    && NSApp.sendAction(action, to: item.target, from: item), "Run Format C Draft")
            }
            try await wait("Clang formats indentation and retains include order and the literal") { same(f.text.string, cFormatted) }
            try need(f.edits == 1 && undo.undoActionName == "Format C Draft", "Formatting uses one native Undo")
            try await c.events.perform { undo.undo() }
            try await wait("Undo restores the exact C draft") { same(f.text.string, cDraft) && !undo.canUndo }
            for tool: LocalEditorDraftFormatter in [.cpp, .objectiveC, .objectiveCPP] {
                let result = await tool.format("int value(){\nreturn 7;\n}\n", tabWidth: 2, insertingTabs: false)
                try need(result == .formatted("int value() {\n  return 7;\n}\n"), "The C-family formatter uses space indentation")
            }
        }
        let swiftSelectionDraft = "// café 🧭\nfunc selected() {\nlet choice=42\nlet unchanged=7\n}\n"
        let selectedSwiftLine = "    let choice = 42"
        let swiftSelectionResult = swiftSelectionDraft.replacingOccurrences(of: "let choice=42", with: selectedSwiftLine)
        let cSelectionDraft = "// café 🧭\nint before=3;\nint choice=42;\nint unchanged=7;\n"
        let selectedCLine = "int choice = 42;"
        let cSelectionResult = cSelectionDraft.replacingOccurrences(of: "int choice=42;", with: selectedCLine)
        let formattingSelections: [(TextSyntaxLanguage, String, String, String)] = [
            (.swift, swiftSelectionDraft, swiftSelectionResult, selectedSwiftLine),
            (.c, cSelectionDraft, cSelectionResult, selectedCLine),
        ]
        for (language, source, expected, changedLine) in formattingSelections {
            let starting = (source as NSString).range(of: "choice")
            let title = "Format \(language.title) Selection"
            await c.check("native-\(language == .swift ? "swift" : "clang")-format-selection", value: try value(source), selection: starting) { f in
                f.owner.update(displayName: "Generated Draft", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                    canSave: false, working: false, canReload: false, needsRecovery: false)
                f.owner.selectLanguage(language)
                f.surface.chooseIndentation(.fourSpaces)
                try await f.presentCurrentSyntax(language)
                guard let item = UIVerification.menuItem("Edit", title), let action = item.action, let undo = f.text.undoManager
                else { throw Failure(stage: "Selection formatter menu") }
                try await c.events.perform {
                    try need(f.native.makeFirstResponder(f.text), "Focus the draft")
                    f.text.setSelectedRange(r(starting.location))
                    try need(!f.owner.validateUserInterfaceItem(item), "Formatting a selection requires a selected line")
                    f.text.setSelectedRange(starting)
                    try need(f.owner.validateUserInterfaceItem(item) && NSApp.sendAction(action, to: item.target, from: item),
                        "Run the selection formatter")
                }
                try await wait("Only the selected line is formatted") { same(f.text.string, expected) }
                try need(f.edits == 1 && f.text.selectedRange() == (expected as NSString).range(of: changedLine)
                    && undo.undoActionName == title, "Format exactly one line, select the replacement and group Undo")
                try await c.events.perform { undo.undo() }
                try await wait("Undo restores the exact selection draft") { same(f.text.string, source) && !undo.canUndo }
                if language == .c {
                    let nested = "int run() {\nint a=4;\nint b=10;\n}\n"
                    let line = (nested as NSString).range(of: "int a=4;")
                    guard let scope = EditorToolchainFormatSelection(line, in: nested) else {
                        throw Failure(stage: "Nested selection scope")
                    }
                    let rejected = await LocalEditorDraftFormatter.c.format(nested, tabWidth: 4, insertingTabs: false, selection: scope.bytes)
                    try need(rejected == .outsideSelection, "Clang’s edits on adjacent lines must never be applied")
                }
            }
        }
        let beforeColumnMove = "key,details,other\nnow,\"one,two\",tail\n"
        let afterColumnMove = "details,key,other\n\"one,two\",now,tail\n"
        let columnSelection = (beforeColumnMove as NSString).range(of: "now")
        await c.check("native-CSV-move-column-retains-selection-and-Undo", value: try value(beforeColumnMove),
                      selection: columnSelection) { f in
            f.owner.update(displayName: "Generated Draft", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                canSave: false, working: false, canReload: false, needsRecovery: false)
            f.disableFileActions()
            f.owner.selectLanguage(.csv)
            try await f.presentCurrentSyntax(.csv)
            guard let undo = f.text.undoManager else { throw Failure(stage: "CSV Move Column Undo manager") }
            @MainActor func selectColumnMove(_ phase: String) async throws -> NSWindow {
                f.native.makeKeyAndOrderFront(nil)
                try need(f.native.makeFirstResponder(f.text), "CSV source accepts keyboard focus")
                try await wait("CSV Move Column is available for \(phase)") {
                    guard let item = UIVerification.menuItem("Edit", "Move Column…") else { return false }
                    return (item.target as? NativeTextEditorWindow) === f.owner && f.owner.validateUserInterfaceItem(item)
                }
                try await c.events.perform {
                    guard let item = UIVerification.menuItem("Edit", "Move Column…"), let action = item.action,
                          (item.target as? NativeTextEditorWindow) === f.owner else { throw Failure(stage: "CSV Move Column menu") }
                    try need(f.native.firstResponder === f.text && f.owner.validateUserInterfaceItem(item),
                        "The CSV document still owns Move Column for \(phase)")
                    try need(NSApp.sendAction(action, to: item.target, from: item), "Open the native table-move review")
                }
                try await wait("Move Column review") { f.native.attachedSheet?.title == "Move Column" }
                guard let sheet = f.native.attachedSheet else { throw Failure(stage: "Move Column review closed") }
                return sheet
            }
            let cancelled = try await selectColumnMove("Cancel")
            try await c.events.perform { cancelled.sendEvent(UIVerification.key("\u{1B}", code: 53, flags: [], window: cancelled)) }
            try await wait("Cancel Move Column without editing") {
                f.native.attachedSheet == nil && f.native.isKeyWindow
            }
            try need(same(f.text.string, beforeColumnMove) && f.edits == 0 && !undo.canUndo,
                "Opening and cancelling Move Column preserves text and Undo")
            let accepted = try await selectColumnMove("confirmation")
            try await c.events.perform { accepted.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: accepted)) }
            try await wait("Apply one table move") { f.native.attachedSheet == nil && same(f.text.string, afterColumnMove) }
            try need(f.text.selectedRange() == (afterColumnMove as NSString).range(of: "now")
                && undo.undoActionName == "Move Column" && f.edits == 1, "Move Column follows the original cell")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, beforeColumnMove) && !undo.canUndo, "One Undo restores the exact table")
        }
        let openNameSwiftDraft = "let café = 1\nprint(café)\n// café is a comment.\n"
        let firstName = (openNameSwiftDraft as NSString).range(of: "café")
        await c.check("native-code-name-across-open-editors", value: try value(openNameSwiftDraft), selection: r(firstName.location + 1)) { first in
            first.owner.selectLanguage(.swift)
            try await first.presentCurrentSyntax(.swift)
            let script = "const café = 3;\nuse(café);\nuse(caféCount);\nconst text = 'café';\n"
            let peer = try await c.make("Peer code names", value: try value(script), selection: r(0))
            peer.owner.selectLanguage(.javascript)
            try await peer.presentCurrentSyntax(.javascript)
            first.native.makeKeyAndOrderFront(nil)
            try await wait("Code search returns to the originating editor") {
                first.native.isKeyWindow && (UIVerification.menuItem("Go", "Find Code Name in Open Editors…")?.target as? NativeTextEditorWindow) === first.owner
            }
            guard let command = UIVerification.menuItem("Go", "Find Code Name in Open Editors…"), let action = command.action else {
                throw Failure(stage: "Open code name menu")
            }
            try await c.events.perform {
                try need(first.native.makeFirstResponder(first.text) && first.owner.validateUserInterfaceItem(command)
                    && NSApp.sendAction(action, to: command.target, from: command), "Go opens the native open-code search")
            }
            let search = first.owner.openSearch
            try await wait("Native open-code search results") { search.window?.isKeyWindow == true && !search.isWorking && search.matches.count == 4 }
            guard let panel = search.window, let old = search.matches.firstIndex(where: { $0.id == peer.owner.openSearchID && $0.line == 2 }) else {
                throw Failure(stage: "Expected exact cross-editor name matches")
            }
            try need(search.query.stringValue == "café" && search.matches.filter { $0.id == first.owner.openSearchID }.map(\.line) == [1, 2],
                "The focused identifier prepopulates the search. Only code names match.")
            search.table.selectRowIndexes(.init(integer: old), byExtendingSelection: false)
            let changedScript = "// moved\n" + script
            peer.surface.install(try value(changedScript))
            try await peer.presentCurrentSyntax(.javascript)
            try await c.events.perform { search.activateSelection(nil) }
            try need(search.window === panel, "A stale result keeps the open-editor search active")
            try await wait("Open-code search refreshes its stale result") { !search.isWorking && search.matches.count == 4 }
            guard let current = search.matches.firstIndex(where: { $0.id == peer.owner.openSearchID && $0.line == 3 }) else {
                throw Failure(stage: "Changed code result did not refresh")
            }
            let range = search.matches[current].range
            search.table.selectRowIndexes(.init(integer: current), byExtendingSelection: false)
            try await c.events.perform { search.activateSelection(nil) }
            try await wait("Open-code result focuses the matching draft") { peer.native.isKeyWindow && peer.text.selectedRange() == range }
            try need(search.window == nil && (changedScript as NSString).substring(with: range) == "café"
                && same(first.text.string, openNameSwiftDraft) && same(peer.text.string, changedScript) && first.edits == 0 && peer.edits == 0,
                "The search selects the exact unsaved-buffer range without changing either draft")
        }
        try await xmlStructure(c)
        try await kotlinStructure(c)
        try await javaStructure(c)
        try await graphQLStructure(c)
        try await protobufStructure(c)
        try await hclStructure(c)
        try await stylesheetStructure(c)
        try await dockerfileStages(c)
        try await codeSnippets(c)
        try await gdScriptEditor(c)
        try await vhdlDeclaration(c)
        let python = """
        class Report:
            async def build(
                self,
            ) -> str: # Keep the header
                text = \"\"\"first
        Unindented inside the string
        \"\"\"
                return text

        # Outside the class
        status = True
        """
        let pythonText = python as NSString
        await c.check("native-Python-fold-and-scope-use-the-complete-multiline-header", value: try value(python),
                      selection: r(pythonText.range(of: "def").location)) { f in
            f.owner.selectLanguage(.python)
            try await f.presentCurrentSyntax(.python)
            guard let menu = UIVerification.menuItem("View", "Code Folding", "Fold Block"), let action = menu.action,
                  let outline = f.surface.outlinePresentation?.value, let lines = f.surface.lineIndex,
                  let layout = f.text.layoutManager, let container = f.text.textContainer else {
                throw Failure(stage: "Python folding, outline and menu")
            }
            let scopes = outline.scrolledScopes(at: lines.starts[5], onLine: 6)
            try need(scopes.map(\.title) == ["Report", "build"]
                && outline.scrolledScopes(at: lines.starts[9], onLine: 10).isEmpty,
                "A dedented string stays in its declaration and an outside comment remains outside")
            let following = pythonText.range(of: "# Outside").location
            func lineY(_ offset: Int) -> CGFloat {
                layout.ensureLayout(for: container)
                return layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: offset), effectiveRange: nil).minY
            }
            let before = lineY(following)
            let headerY = lineY(pythonText.range(of: "# Keep").location)
            try need(f.surface.canFoldLine(1) && f.surface.canFoldLine(2) && f.owner.validateUserInterfaceItem(menu),
                "Multiline Python declaration exposes the native fold on its first line")
            try await c.events.perform { try need(NSApp.sendAction(action, to: menu.target, from: menu), "Fold Python suite menu dispatch") }
            try need(f.surface.isCodeFolded(on: 2) && lineY(following) < before
                && lineY(pythonText.range(of: "# Keep").location) == headerY && lineY(following) > headerY
                && same(f.text.string, python) && f.edits == 0, "Python fold hides the suite and preserves header and outside comments")
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-python-fold.png"))
            }
        }
        let liveDraft = "{\n  \"key🧭\"\n    true\n}"
        await c.check("native-live-JSON-problem-navigates-and-retires-on-edit", value: try value(liveDraft), selection: r(0)) { f in
            f.owner.selectLanguage(.json)
            try await f.presentCurrentSyntax(.json)
            let offset = NSMaxRange((liveDraft as NSString).range(of: #""key🧭""#))
            guard let next = UIVerification.menuItem("Go", "Next Issue"), let action = next.action,
                  let repair = UIVerification.menuItem("Edit", "JSON", "Repair Missing Delimiter"),
                  let content = f.native.contentView,
                  let fix = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton })
                      .first(where: { $0.accessibilityIdentifier() == "editor-repair-issue" }),
                  let undo = f.text.undoManager else {
                throw Failure(stage: "live-JSON-issue-menu")
            }
            try need(f.surface.issues.first?.offset == offset && f.surface.issues.first?.line == 2
                && f.text.diagnosticRanges == [r(offset - 1, 1)]
                && f.owner.validateUserInterfaceItem(next) && f.owner.validateUserInterfaceItem(repair) && fix.isHidden,
                "live-issue-published-at-UTF16-offset")
            var preferences = EditorPreferences()
            preferences.showsLiveSyntaxIssues = false
            f.owner.applyEditorPreferences(preferences, pointSize: 13)
            try need(f.surface.issues.isEmpty && f.text.diagnosticRanges.isEmpty && !f.owner.validateUserInterfaceItem(next),
                "live-issues-preference-clears-automatic-presentation")
            preferences.showsLiveSyntaxIssues = true
            f.owner.applyEditorPreferences(preferences, pointSize: 19.5)
            try await f.presentCurrentSyntax(.json)
            try await c.events.perform { try need(NSApp.sendAction(action, to: next.target, from: next), "live-issue-navigation") }
            try need(f.text.selectedRange() == r(offset) && f.owner.navigationStatus.contains("colon")
                && !fix.isHidden && fix.toolTip?.contains("colon") == true && f.edits == 0,
                "live-issue-navigation-preserves-original")
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-live-json-issue.png"))
            }
            try await c.events.perform { fix.performClick(nil) }
            try await c.drain(f)
            try need(f.surface.issues.isEmpty && f.text.diagnosticRanges.isEmpty && fix.isHidden, "editing-retires-stale-diagnostic")
            try await f.presentCurrentSyntax(.json)
            try need(f.surface.issues.isEmpty && f.edits == 1 && f.text.string == "{\n  \"key🧭\":\n    true\n}"
                && undo.undoActionName == "Repair Missing JSON Delimiter", "repair-inserts-only-the-colon-and-keeps-native-Undo")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, liveDraft) && !undo.canUndo && undo.canRedo, "one-Undo-restores-the-exact-malformed-source")
        }
        let twoMissing = #"{"enabled" true "name": "example"}"#
        await c.check("native-JSON-repair-refuses-multiple-missing-delimiters", value: try value(twoMissing), selection: r(0)) { f in
            f.owner.selectLanguage(.json)
            try await f.presentCurrentSyntax(.json)
            guard let repair = UIVerification.menuItem("Edit", "JSON", "Repair Missing Delimiter"), let action = repair.action else {
                throw Failure(stage: "JSON-repair-menu")
            }
            try await c.events.perform { try need(NSApp.sendAction(action, to: repair.target, from: repair), "attempt-one-repair") }
            try await c.drain(f)
            try need(same(f.text.string, twoMissing) && f.edits == 0 && f.text.undoManager?.canUndo == false
                && f.owner.navigationStatus.contains("could not verify a single missing delimiter"), "partial-repair-did-not-touch-the-buffer")
        }
        let repairable = "// Keep this comment.\n{\"z\":1 /* Context */ \"name\":\"Orion 🧭\",\"n\":1e+09}\n"
        await c.check("native-fix-and-format-JSONC-undo", value: try value(repairable),
                      selection: (repairable as NSString).range(of: "Orion 🧭")) { f in
            f.owner.selectLanguage(.jsonc)
            try await f.presentCurrentSyntax(.jsonc)
            guard let command = UIVerification.menuItem("Edit", "JSON", "Fix and Format JSON"),
                  let action = command.action, let undo = f.text.undoManager,
                  let offered = f.surface.issues.first?.jsonRepair else { throw Failure(stage: "fix-and-format-menu") }
            try need(f.owner.validateUserInterfaceItem(command), "one-repair-enables-fix-and-format")
            try await c.events.perform { try need(NSApp.sendAction(action, to: command.target, from: command), "fix-and-format-dispatch") }
            try await c.drain(f)
            try await f.presentCurrentSyntax(.jsonc)
            let formatted = f.text.string
            try need(f.surface.issues.isEmpty && formatted.hasPrefix("// Keep this comment.\n{\n")
                && formatted.contains("/* Context */") && formatted.contains("\"n\": 1e+09")
                && (formatted as NSString).substring(with: f.text.selectedRange()) == "Orion 🧭"
                && f.edits == 1 && undo.undoActionName == "Fix and Format JSON"
                && !f.owner.validateUserInterfaceItem(command), "fix-then-indent-preserves-tokens-selection-and-Undo")
            try need(EditorJSONFormatting.plan(.repairAndIndent(.fresh, offered), text: formatted,
                selection: r(0), maximumBytes: 4096, allowsComments: true) == .refused(.noJSONPunctuationRepair(offered.kind)),
                "a-repair-offered-for-another-generation-does-not-edit-a-valid-document")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, repairable) && !undo.canUndo && undo.canRedo, "Undo-restores-exact-invalid-input")
            try await c.events.perform { undo.redo() }; try await c.drain(f)
            try need(same(f.text.string, formatted), "Redo-restores-one-repaired-and-indented-edit")
        }
        let missingClosing = "{\n  \"items\": [\"🧭\"]\n"
        await c.check("native-JSON-repairs-one-missing-closing-brace", value: try value(missingClosing), selection: r(0)) { f in
            f.owner.selectLanguage(.json)
            try await f.presentCurrentSyntax(.json)
            let offset = (missingClosing as NSString).length - 1
            guard let repair = UIVerification.menuItem("Edit", "JSON", "Repair Missing Delimiter"),
                  let action = repair.action, let undo = f.text.undoManager else {
                throw Failure(stage: "JSON-closing-repair-menu")
            }
            try need(f.surface.issues.first?.offset == offset
                && f.surface.issues.first?.missingDelimiter == .closingBrace
                && f.text.diagnosticRanges == [r(offset - 1, 1)]
                && f.owner.validateUserInterfaceItem(repair), "a single missing brace is offered at the end of the existing value")
            try await c.events.perform { try need(NSApp.sendAction(action, to: repair.target, from: repair), "repair one closing brace") }
            try await c.drain(f)
            try await f.presentCurrentSyntax(.json)
            try need(same(f.text.string, "{\n  \"items\": [\"🧭\"]}\n") && f.surface.issues.isEmpty
                && f.edits == 1 && undo.undoActionName == "Repair Missing JSON Delimiter",
                "one added brace preserves all original text and the terminal newline")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, missingClosing) && !undo.canUndo && undo.canRedo,
                "Undo restores the draft before inserting the closing brace")
        }
        let trailingComma = "[\n  \"🧭\",\n]"
        await c.check("native-JSON-removes-the-marked-trailing-comma-with-one-Undo", value: try value(trailingComma), selection: r(0)) { f in
            f.owner.selectLanguage(.json)
            try await f.presentCurrentSyntax(.json)
            let comma = (trailingComma as NSString).range(of: ",")
            guard let repair = UIVerification.menuItem("Edit", "JSON")?.submenu?.items.first(where: {
                $0.action == NSSelectorFromString("performLineCommand:") && $0.tag == 10
            }), let action = repair.action, let undo = f.text.undoManager else { throw Failure(stage: "JSON-trailing-comma-menu") }
            try need(f.surface.issues.first?.offset == comma.location && f.text.diagnosticRanges == [comma]
                && f.owner.validateUserInterfaceItem(repair) && repair.title == "Remove Trailing Comma",
                "diagnostic and menu identify the comma after the Unicode value")
            try await c.events.perform { try need(NSApp.sendAction(action, to: repair.target, from: repair), "remove the one marked comma") }
            try await c.drain(f)
            try await f.presentCurrentSyntax(.json)
            let expected = (trailingComma as NSString).replacingCharacters(in: comma, with: "")
            try need(same(f.text.string, expected) && f.surface.issues.isEmpty && f.edits == 1
                && undo.undoActionName == "Remove Trailing Comma", "only the marked separator changed")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, trailingComma) && !undo.canUndo && undo.canRedo, "one Undo restores the original comma")
            f.owner.selectLanguage(.jsonc)
            try await f.presentCurrentSyntax(.jsonc)
            try need(!f.owner.validateUserInterfaceItem(repair) && f.surface.issues.isEmpty,
                "the same comma is valid in JSON with Comments")
        }
        let jsonl = "\"🧭\"\n/* unfinished\n{\"valid\":true}\n[1,]\n"
        await c.check("native-JSON-Lines-keeps-records-independent", value: try value(jsonl), selection: r(0)) { f in
            f.owner.selectLanguage(.jsonLines)
            try await f.presentCurrentSyntax(.jsonLines)
            let syntax = await Task.detached { TextSyntax.color(jsonl, language: .jsonLines) }.value
            let nextLineKey = (jsonl as NSString).range(of: "\"valid\"")
            guard case .tokens(let tokens) = syntax, tokens.contains(.init(range: nextLineKey, kind: .property)),
                  let menu = UIVerification.menuItem("Edit", "JSON")?.submenu,
                  let check = menu.items.first(where: { $0.action == NSSelectorFromString("checkDocumentSyntax:") && $0.tag == 0 }),
                  let schema = menu.items.first(where: { $0.action == check.action && $0.tag == 1 }),
                  let action = check.action else { throw Failure(stage: "JSON-Lines-record-lexing-and-native-menu") }
            try need(f.owner.validateUserInterfaceItem(check) && check.title == "Check JSON Lines"
                && !f.owner.validateUserInterfaceItem(schema) && f.surface.issues.map(\.line) == [2, 4]
                && f.text.diagnosticRanges.count == 2,
                "separate JSON Lines findings appear while editing before the explicit check")
            try await c.events.perform { try need(NSApp.sendAction(action, to: check.target, from: check), "JSON-Lines-native-menu-dispatch") }
            try await wait("JSON-Lines-issue-sheet-shows-all-bounded-findings") {
                f.native.attachedSheet?.isKeyWindow == true && f.surface.issues.map(\.line) == [2, 4]
            }
            guard let sheet = f.native.attachedSheet else { throw Failure(stage: "JSON-Lines-sheet") }
            try await c.events.perform { sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet)) }
            try await wait("JSON-Lines-location-and-no-edit") {
                f.native.attachedSheet == nil && f.text.selectedRange() == r((jsonl as NSString).range(of: "/*").location)
            }
            let f8 = String(UnicodeScalar(NSF8FunctionKey)!)
            let issues = f.surface.issues
            try need(issues.count == 2, "two independent JSON Lines issues remained after the first jump")
            try await c.events.perform {
                let next = UIVerification.key(f8, code: 100, flags: [], window: f.native)
                let previous = UIVerification.key(f8, code: 100, flags: .shift, window: f.native)
                try need(NSApp.mainMenu?.performKeyEquivalent(with: next) == true
                    && f.text.selectedRange() == r(issues[1].offset), "F8 reaches the next actual issue")
                try need(NSApp.mainMenu?.performKeyEquivalent(with: previous) == true
                    && f.text.selectedRange() == r(issues[0].offset), "Shift-F8 reaches the previous actual issue")
                try need(NSApp.mainMenu?.performKeyEquivalent(with: previous) == true
                    && f.text.selectedRange() == r(issues[1].offset), "Shift-F8 wraps to the last issue")
            }
            guard let review = UIVerification.menuItem("Go", "Review Issues…"), let reviewAction = review.action else {
                throw Failure(stage: "JSON Lines review menu")
            }
            try await c.events.perform { try need(NSApp.sendAction(reviewAction, to: review.target, from: review), "reopen checked findings") }
            try await wait("JSON Lines review sheet") { f.native.attachedSheet?.isKeyWindow == true }
            guard let reviewSheet = f.native.attachedSheet else { throw Failure(stage: "JSON Lines review sheet") }
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(reviewSheet, to: evidence.appendingPathComponent("editor-json-lines-issues.png"))
            }
            try await c.events.perform { reviewSheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: reviewSheet)) }
            try await wait("JSON Lines review selects the current issue") {
                f.native.attachedSheet == nil && f.text.selectedRange() == r(issues[1].offset)
            }
            let clipboard = NSPasteboard.withUniqueName()
            f.owner.navigationPasteboardForVerification = clipboard
            defer { f.owner.navigationPasteboardForVerification = nil; clipboard.releaseGlobally() }
            @MainActor func issueCopyButton() async throws -> NSButton {
                try await wait("The editor regains focus for issue review") { f.native.isKeyWindow }
                try await c.events.perform {
                    try need(NSApp.sendAction(reviewAction, to: review.target, from: review), "Open the current issues")
                }
                try await wait("The issues sheet offers Copy Issue") { f.native.attachedSheet?.isKeyWindow == true }
                guard let view = f.native.attachedSheet?.contentView,
                      let button = UIVerification.viewTree(from: view).compactMap({ $0 as? NSButton })
                        .first(where: { $0.accessibilityIdentifier() == "editor-copy-issue" }), button.isEnabled
                else { throw Failure(stage: "Copy Issue was not offered") }
                return button
            }
            let copy = try await issueCopyButton()
            try await c.events.perform { copy.performClick(nil) }
            let selectedIssue = issues[1]
            let expected = "Line \(selectedIssue.line), column \(selectedIssue.column) — " + selectedIssue.message
            try await wait("Copy Issue uses the checked selected diagnostic") {
                f.native.attachedSheet == nil && clipboard.string(forType: .string) == expected
                    && f.owner.navigationStatus == "Copied the issue."
            }
            let stale = try await issueCopyButton()
            clipboard.clearContents()
            try need(clipboard.setString("New clipboard contents", forType: .string), "Set the isolated clipboard")
            try await c.events.perform { stale.performClick(nil) }
            try await wait("Copy Issue leaves a newer clipboard alone") {
                f.native.attachedSheet == nil && clipboard.string(forType: .string) == "New clipboard contents"
                    && f.owner.navigationStatus == "The clipboard changed. Copy the issue again."
            }
            try need(same(f.text.string, jsonl) && f.edits == 0 && f.text.undoManager?.canUndo == false,
                "JSON-Lines-check-keeps-document-bytes")
        }
        let records = "{\"keep\":  1}\n  {\"word\": \"🧭 Orion\"}\n[ 2, 3 ]\n  null \n"
        let recordSource = records as NSString
        let range = recordSource.range(of: "  {\"word\": \"🧭 Orion\"}\n[ 2, 3 ]\n")
        await c.check("native-compact-selected-JSON-records-preserves-line-boundaries", value: try value(records), selection: range) { f in
            f.owner.selectLanguage(.jsonLines)
            guard let item = UIVerification.menuItem("Edit", "JSON", "Compact JSON Records")
                        ?? UIVerification.menuItem("Edit", "JSON", "Compact JSON"),
                  let action = item.action, let undo = f.text.undoManager else { throw Failure(stage: "JSON Lines compact menu") }
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(item) && item.title == "Compact JSON Records"
                    && NSApp.sendAction(action, to: item.target, from: item), "compact records through the ordinary menu action")
            }
            try await c.drain(f)
            let compacted = "{\"word\":\"🧭 Orion\"}\n[2,3]"
            let expected = "{\"keep\":  1}\n" + compacted + "\n  null \n"
            try need(same(f.text.string, expected) && f.text.selectedRange() == (expected as NSString).range(of: compacted)
                && undo.undoActionName == "Compact JSON Records" && f.edits == 1, "compact the selected records only as one Undo")
            try await c.events.perform { undo.undo() }
            try await c.drain(f)
            try need(same(f.text.string, records) && f.edits == 2, "Undo restores all separators and spaces")
            try await c.events.perform {
                f.text.setSelectedRange(r(NSMaxRange(recordSource.range(of: "🧭"))))
                try need(NSApp.sendAction(action, to: item.target, from: item), "compact the record under the caret")
            }
            try await c.drain(f)
            let firstOnly = "{\"keep\":  1}\n{\"word\":\"🧭 Orion\"}\n[ 2, 3 ]\n  null \n"
            try need(same(f.text.string, firstOnly) && f.text.selectedRange() == r(NSMaxRange((firstOnly as NSString).range(of: "🧭")))
                && f.edits == 3, "a single-record command keeps the caret on its original token")
        }
        let malformedRecords = "[ 1 ]\n[\"🧭\" 2]\n"
        await c.check("native-compact-JSON-records-refuses-entire-invalid-selection", value: try value(malformedRecords),
                      selection: r(0, malformedRecords.utf16.count)) { f in
            f.owner.selectLanguage(.jsonLines)
            guard let item = UIVerification.menuItem("Edit", "JSON", "Compact JSON Records")
                        ?? UIVerification.menuItem("Edit", "JSON", "Compact JSON"),
                  let action = item.action else { throw Failure(stage: "JSON Lines refusal menu") }
            try await c.events.perform { try need(NSApp.sendAction(action, to: item.target, from: item), "validate the selected records") }
            try await c.drain(f)
            let insertion = NSMaxRange((malformedRecords as NSString).range(of: #""🧭""#))
            try need(same(f.text.string, malformedRecords) && f.edits == 0 && f.text.undoManager?.canUndo == false
                && f.surface.issues.first?.offset == insertion && f.surface.issues.first?.line == 2
                && f.surface.issues.first?.missingDelimiter == nil && f.text.diagnosticRanges == [r(insertion - 1, 1)],
                "a malformed selected record leaves valid neighbors untouched and marks the exact missing comma")
        }
        let schemaDraft = "{\n  \"label\": \"🧭\",\n  \"enabled\": 2,\n  \"port\": 0\n}"
        await c.check("native-live-schema-marks-exact-draft-and-rejects-an-older-schema", value: try value(schemaDraft),
                      selection: r(0)) { f in
            f.owner.selectLanguage(.json)
            guard let content = f.native.contentView,
                  let control = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton })
                      .first(where: { $0.accessibilityIdentifier() == "editor-json-schema" }) else {
                throw Failure(stage: "native-schema-footer-control")
            }
            try need(control.isHidden, "No schema action is added to the footer before a selection")
            let schema = ##"{"properties":{"enabled":{"$ref":"#toggle"},"port":{"minimum":1}},"$defs":{"toggle":{"$anchor":"toggle","type":"boolean"}}}"##
            f.owner.setJSONSchemaForVerification(schema, fileName: "Service.schema.json")
            try need(!control.isHidden && control.toolTip == "Service.schema.json"
                && control.accessibilityValue() as? String == "Service.schema.json", "The active schema is named in the footer")
            f.owner.selectLanguage(.swift)
            try need(control.isHidden, "The schema control is specific to JSON")
            f.owner.selectLanguage(.json)
            try need(!control.isHidden && control.toolTip == "Service.schema.json", "The selected schema remains for this draft")
            let generation = f.surface.generation
            let prepared = try await f.preparedSyntax(.json)
            let enabled = (schemaDraft as NSString).range(of: "2")
            let port = (schemaDraft as NSString).range(of: "0")
            try need(f.surface.present(prepared, for: generation)
                && f.surface.issues.map(\.line) == [3, 4]
                && f.text.diagnosticRanges == [enabled, port], "Live schema uses exact UTF-16 value offsets")
            guard let next = UIVerification.menuItem("Go", "Next Issue"), let action = next.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "live-schema-navigation") }
            try await c.events.perform { try need(NSApp.sendAction(action, to: next.target, from: next), "Navigate first live schema finding") }
            try need(f.text.selectedRange() == r(enabled.location) && f.edits == 0, "F8 locates the exact first schema value")
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-live-schema.png"))
            }
            f.owner.setJSONSchemaForVerification("true")
            try need(f.surface.present(prepared, for: generation) && f.surface.issues.isEmpty && f.text.diagnosticRanges.isEmpty,
                     "A schema replacement invalidates an earlier delivery with the same draft generation")
            try await f.presentCurrentSyntax(.json)
            try need(f.surface.issues.isEmpty && !undo.canUndo, "Changing the schema never creates a text edit")
            f.owner.setJSONSchemaForVerification(schema)
            try await c.events.perform { f.text.insertText("true", replacementRange: enabled) }
            try need(f.surface.issues.isEmpty, "A native edit retires findings from its previous draft")
            try await f.presentCurrentSyntax(.json)
            try need(f.surface.issues.map(\.line) == [4] && f.text.diagnosticRanges == [r(port.location + 3, 1)],
                     "Only the remaining schema finding is displayed after correction")
            var prefs = EditorPreferences(); prefs.showsLiveSyntaxIssues = false
            f.owner.applyEditorPreferences(prefs, pointSize: 13)
            try await f.presentCurrentSyntax(.json)
            try need(f.surface.issues.isEmpty && f.text.diagnosticRanges.isEmpty && undo.canUndo,
                     "Live checking follows the existing preference and keeps the native Undo")
        }
        let propertyDraft = "{\n  \"network\": false,\n  \"po\n}"
        await c.check("native-JSON-schema-property-completes-with-one-Undo", value: try value(propertyDraft),
                      selection: r(NSMaxRange((propertyDraft as NSString).range(of: "\"po")))) { f in
            f.owner.selectLanguage(.json)
            f.owner.setJSONSchemaForVerification(#"""
                {"properties":{"pool":true},"dependentSchemas":{"network":{
                 "if":{"required":["network"],"properties":{"network":{"const":false}}},
                 "then":{"required":["port"],"properties":{"network":true,"pool":true},
                 "additionalProperties":{"type":"integer","default":8443,"description":"The port used by the local service."}}}}}
                """#)
            guard let complete = UIVerification.menuItem("Edit", "JSON", "Complete from JSON Schema…"),
                  let forget = UIVerification.menuItem("Edit", "JSON", "Forget Local JSON Schema"), let remove = forget.action,
                  let current = UIVerification.menuItem("Edit", "JSON", "Check Against Current JSON Schema"),
                  let undo = f.text.undoManager else { throw Failure(stage: "schema-property-menu-and-undo-owner") }
            try need(f.owner.validateUserInterfaceItem(complete) && f.owner.validateUserInterfaceItem(current),
                "property-completion-and-validation-share-one-schema")
            @MainActor func pressCompletionShortcut() throws {
                let key = UIVerification.key(String(UnicodeScalar(NSF5FunctionKey)!), code: 96, flags: [], window: f.native)
                try need(NSApp.mainMenu?.performKeyEquivalent(with: key) == true, "schema-property-native-shortcut")
            }
            try await c.events.perform { try pressCompletionShortcut() }
            try await wait("native schema candidates are ready") { f.native.attachedSheet?.isKeyWindow == true }
            try need(same(f.text.string, propertyDraft) && !undo.canUndo, "showing-suggestions-does-not-edit")
            guard let sheet = f.native.attachedSheet else { throw Failure(stage: "schema-property-candidates") }
            let rows = sheet.contentView.flatMap { UIVerification.viewTree(from: $0).compactMap { $0 as? NSTableView }.first }
            try need(rows?.numberOfRows == 2, "an existing property activates a required name without a declared property")
            @MainActor func defaultCheckbox(in sheet: NSWindow) -> NSButton? {
                sheet.contentView.flatMap { UIVerification.viewTree(from: $0).compactMap { $0 as? NSButton }
                    .first(where: { $0.title == "Use declared defaults" }) }
            }
            try need(defaultCheckbox(in: sheet)?.state == .on, "validated-defaults-are-enabled-in-the-native-picker")
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(sheet, to: evidence.appendingPathComponent("editor-schema-property-hints.png"))
            }
            try await c.events.perform { sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet)) }
            let expected = "{\n  \"network\": false,\n  \"port\": 8443\n}"
            try await wait("native schema property inserted") { f.native.attachedSheet == nil && f.text.string == expected }
            try need(f.text.selectedRange() == (expected as NSString).range(of: "8443") && f.edits == 1
                && undo.undoActionName == "Complete JSON Property", "completion-selects-the-value-and-registers-one-Undo")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, propertyDraft) && !undo.canUndo && undo.canRedo, "one-Undo-restores-the-unfinished-property")
            try await c.events.perform {
                f.text.setSelectedRange(r(NSMaxRange((propertyDraft as NSString).range(of: "\"po"))))
                try pressCompletionShortcut()
            }
            try await wait("native schema candidates are ready after Undo") { f.native.attachedSheet?.isKeyWindow == true }
            guard let second = f.native.attachedSheet, let option = defaultCheckbox(in: second) else {
                throw Failure(stage: "schema-property-default-option-after-undo")
            }
            try await c.events.perform {
                option.performClick(nil)
                try need(option.state == .off, "retire-defaults-for-this-insertion")
                second.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: second))
            }
            let placeholder = "{\n  \"network\": false,\n  \"port\": null\n}"
            try await wait("native schema property inserted with placeholder") {
                f.native.attachedSheet == nil && f.text.string == placeholder
            }
            try need(f.text.selectedRange() == (placeholder as NSString).range(of: "null"),
                "schema-property-default-option-keeps-the-selected-placeholder")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, propertyDraft) && !undo.canUndo, "opted-out-insertion-keeps-one-Undo")
            try await c.events.perform { try need(NSApp.sendAction(remove, to: forget.target, from: forget), "schema-forget-action") }
            try need(!f.owner.validateUserInterfaceItem(current), "forget-retires-local-schema")
        }
        let valueDraft = "{\"profile\": null}"
        let placeholder = (valueDraft as NSString).range(of: "null")
        await c.check("native-JSON-schema-value-completion-keeps-one-Undo", value: try value(valueDraft),
                      selection: placeholder) { f in
            f.owner.selectLanguage(.json)
            f.owner.setJSONSchemaForVerification(##"""
                {"properties":{"profile":{"allOf":[{"type":"string"},{"not":{"const":"preview"}},
                    {"oneOf":[{"$ref":"#configuration"},{"enum":["preview","production"]},{"const":"production"}]}]}},
                 "$defs":{"profile":{"$anchor":"configuration","const":"development","default":"development","format":"build-profile"}}}
                """##)
            guard let undo = f.text.undoManager else { throw Failure(stage: "schema-value-undo-owner") }
            try await c.events.perform {
                let key = UIVerification.key(String(UnicodeScalar(NSF5FunctionKey)!), code: 96, flags: [], window: f.native)
                try need(NSApp.mainMenu?.performKeyEquivalent(with: key) == true, "schema-value-native-shortcut")
            }
            try await wait("native schema value choices are ready") { f.native.attachedSheet?.isKeyWindow == true }
            try need(same(f.text.string, valueDraft) && !undo.canUndo, "showing-values-does-not-edit")
            guard let sheet = f.native.attachedSheet else { throw Failure(stage: "schema-value-candidates") }
            let choices = sheet.contentView.flatMap { UIVerification.viewTree(from: $0).compactMap { $0 as? NSTableView }.first }
            try need(choices?.numberOfRows == 1, "the visible choice satisfies every allOf rule and exactly one alternative")
            if let choices, let scroll = choices.enclosingScrollView {
                let height = scroll.contentSize.height
                try need(height >= choices.rowHeight && height < choices.rowHeight * 1.5,
                    "a short choice sheet fits its visible row")
            } else { throw Failure(stage: "schema-value-choice-viewport") }
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(sheet, to: evidence.appendingPathComponent("editor-schema-default-hint.png"))
            }
            try await c.events.perform { sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet)) }
            let expected = "{\"profile\": \"development\"}"
            try await wait("native schema value inserted") { f.native.attachedSheet == nil && f.text.string == expected }
            try need(f.text.selectedRange() == r((expected as NSString).length - 1) && f.edits == 1
                && undo.undoActionName == "Complete JSON Value", "completion-replaces-only-the-value")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, valueDraft) && !undo.canUndo && undo.canRedo, "one-Undo-restores-the-placeholder")
            let originalPresentation = InterfacePresentation.shared.settings
            let enlarged = BrowserSettings(persist: false)
            enlarged.interfaceSize = .init(150)
            InterfacePresentation.shared.bind(enlarged)
            defer { if let originalPresentation { InterfacePresentation.shared.bind(originalPresentation) } }
            f.owner.setJSONSchemaForVerification(#"{"properties":{"profile":{"type":"string","examples":[false,"staging 🧭","staging 🧭"],"description":"Local build configuration."}}}"#)
            try await c.events.perform {
                f.text.setSelectedRange(placeholder)
                let key = UIVerification.key(String(UnicodeScalar(NSF5FunctionKey)!), code: 96, flags: [], window: f.native)
                try need(NSApp.mainMenu?.performKeyEquivalent(with: key) == true, "schema-example-native-shortcut")
            }
            try await wait("native schema example is ready") { f.native.attachedSheet?.isKeyWindow == true }
            guard let example = f.native.attachedSheet, let content = example.contentView,
                  let table = UIVerification.viewTree(from: content).compactMap({ $0 as? NSTableView }).first else {
                throw Failure(stage: "schema-example-native-list")
            }
            try need(table.numberOfRows == 1 && same(f.text.string, valueDraft) && !undo.canUndo,
                "native choices omit invalid and duplicate examples without editing")
            if let scroll = table.enclosingScrollView {
                try need(table.rowHeight == 54 && scroll.contentSize.height >= table.rowHeight
                    && scroll.contentSize.height < table.rowHeight * 1.5, "the 150-percent choice fits without clipping")
            } else { throw Failure(stage: "schema-example-choice-viewport") }
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(example, to: evidence.appendingPathComponent("editor-schema-example-hint.png"))
            }
            try await c.events.perform { example.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: example)) }
            try await wait("native schema example inserted") {
                f.native.attachedSheet == nil && f.text.string == "{\"profile\": \"staging 🧭\"}"
            }
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, valueDraft) && !undo.canUndo, "Example selection is one native Undo")
        }
        let repeatedValue = "[1e0,1]"
        await c.check("native-JSON-schema-completion-and-check-share-array-uniqueness", value: try value(repeatedValue),
                      selection: r(5, 1)) { f in
            f.owner.selectLanguage(.json)
            f.owner.setJSONSchemaForVerification(#"{"items":{"enum":[1,2],"default":1},"uniqueItems":true}"#)
            guard let check = UIVerification.menuItem("Edit", "JSON", "Check Against Current JSON Schema"),
                  let action = check.action, let undo = f.text.undoManager else {
                throw Failure(stage: "unique-array-menu-and-undo-owner")
            }
            try await c.events.perform {
                let key = UIVerification.key(String(UnicodeScalar(NSF5FunctionKey)!), code: 96, flags: [], window: f.native)
                try need(NSApp.mainMenu?.performKeyEquivalent(with: key) == true, "complete the selected array item")
            }
            try await wait("unique-array-value-sheet") { f.native.attachedSheet?.isKeyWindow == true }
            guard let values = f.native.attachedSheet else { throw Failure(stage: "unique-array-values") }
            try await c.events.perform { values.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: values)) }
            try await wait("accept the first unused array value") { f.native.attachedSheet == nil && f.text.string == "[1e0,2]" }
            try need(f.edits == 1 && undo.undoActionName == "Complete JSON Value", "the reused value is excluded without changing its sibling")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, repeatedValue) && f.edits == 2 && !undo.canUndo, "Undo restores the original array")
            try need(!f.surface.canGoToLine, "the check can finish before the line index is prepared")
            try await c.events.perform { try need(NSApp.sendAction(action, to: check.target, from: check), "validate the restored array") }
            try await wait("duplicate-array-item-jump-without-a-sheet") {
                f.native.attachedSheet == nil && f.surface.issues.count == 1 && f.text.selectedRange() == r(5)
            }
            try need(f.text.diagnosticRanges == [r(5, 1)] && same(f.text.string, repeatedValue)
                && f.edits == 2 && undo.canRedo, "validation marks only the later item and keeps the Undo state")
        }
        await c.check("native-menu-duplicate-one-Undo-Redo", value: basic, selection: r(0)) { f in
            let generation = f.surface.generation
            try await c.events.perform { try f.send(0) }; try await c.drain(f)
            try need(same(f.text.string, "A\nA\nB") && f.text.selectedRange() == r(2)
                && f.edits == 1 && f.proxy.calls == 1 && f.surface.generation != generation, "one-native-replacement-and-generation")
            guard let undo = f.text.undoManager else { throw Failure(stage: "native-text-Undo-manager") }
            try need(undo.canUndo && undo.undoActionName == "Duplicate Lines", "native-line-command-action-name")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, "A\nB") && !undo.canUndo && undo.canRedo && f.edits == 2, "one-Undo-exact-original")
            f.facts["nativeUndoSelection"] = [f.text.selectedRange().location, f.text.selectedRange().length]
            try await c.events.perform { undo.redo() }; try await c.drain(f)
            try need(same(f.text.string, "A\nA\nB") && !undo.canRedo && undo.canUndo && f.edits == 3, "one-Redo-exact-result")
            f.facts["nativeRedoSelection"] = [f.text.selectedRange().location, f.text.selectedRange().length]
        }
        let commentedSource = "  let compass = \"🧭\"\n\tlet value = 2\n"
        await c.check("native-comment-toggle-Undo-Redo-language", value: try value(commentedSource), selection: r(0, commentedSource.utf16.count)) { f in
            guard let item = UIVerification.menuItem("Edit", "Lines", "Toggle Line Comment"), let action = item.action else {
                throw Failure(stage: "actual-comment-menu-item")
            }
            try need(!f.owner.validateUserInterfaceItem(item), "plain-text-comment-disabled")
            f.owner.selectLanguage(.swift)
            try need(f.owner.validateUserInterfaceItem(item), "swift-comment-enabled")
            try await c.events.perform { try need(NSApp.sendAction(action, to: item.target, from: item), "native-comment-action") }
            try await c.drain(f)
            let expected = "  // let compass = \"🧭\"\n\t// let value = 2\n"
            try need(same(f.text.string, expected) && f.edits == 1, "native-comment-keeps-indentation-and-unicode")
            guard let undo = f.text.undoManager else { throw Failure(stage: "comment-Undo-manager") }
            try need(undo.undoActionName == "Toggle Line Comment", "comment-Undo-action-name")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, commentedSource) && f.edits == 2, "comment-single-Undo")
            try await c.events.perform { undo.redo() }; try await c.drain(f)
            try need(same(f.text.string, expected) && f.edits == 3, "comment-single-Redo")
            try await c.events.perform {
                // Native Redo leaves its ordinary insertion caret at EOF.
                // Reselect the block the user intends to uncomment.
                f.text.selectAll(nil)
                try need(NSApp.sendAction(action, to: item.target, from: item), "native-uncomment-action")
            }
            try await c.drain(f)
            try need(same(f.text.string, commentedSource) && f.edits == 4, "native-toggle-removes-one-layer")
            f.owner.selectLanguage(.json)
            try need(!f.owner.validateUserInterfaceItem(item), "strict-json-comment-disabled")
            f.owner.selectLanguage(.jsonc)
            try need(f.owner.validateUserInterfaceItem(item), "jsonc-comment-enabled")
            try await c.events.perform {
                f.text.selectAll(nil)
                try need(NSApp.sendAction(action, to: item.target, from: item), "native-jsonc-comment-action")
            }
            try await c.drain(f)
            try need(same(f.text.string, expected) && f.edits == 5, "jsonc-comment-same-native-owner")
            try await c.events.perform { undo.undo() }; try await c.drain(f)
            try need(same(f.text.string, commentedSource) && f.edits == 6, "jsonc-comment-native-Undo")
        }
        await c.check("identical-lines-select-only", value: try value("x\nx"), selection: r(0)) { f in
            let generation = f.surface.generation
            var steps: [[String: Any]] = []
            for (tag, expected) in [(2, r(2)), (1, r(0))] {
                let command: EditorLineCommand = tag == 2 ? .moveLinesDown : .moveLinesUp
                let plan = EditorLineCommands.plan(command, text: f.text.string,
                    selection: f.text.selectedRange(), maximumBytes: TextDocumentValue.maximumBytes)
                let kind: String
                switch plan { case .select, .selectCodeNames: kind = "select"; case .replace: kind = "replace"; case .unchanged: kind = "unchanged"; case .refused: kind = "refused" }
                steps.append(["tag": tag, "before": f.diagnostics(), "matchesFixtureBefore": same(f.text.string, "x\nx"), "planKindBefore": kind])
                f.facts["selectionSteps"] = steps
                try await c.events.perform { try f.send(tag) }; try await c.drain(f)
                steps[steps.count - 1]["afterMatchesFixture"] = same(f.text.string, "x\nx")
                steps[steps.count - 1]["afterSelection"] = [f.text.selectedRange().location, f.text.selectedRange().length]
                steps[steps.count - 1]["afterGenerationMatches"] = f.surface.generation == generation
                f.facts["selectionSteps"] = steps
                try need(same(f.text.string, "x\nx") && f.text.selectedRange() == expected
                    && f.surface.generation == generation && f.edits == 0 && f.proxy.calls == 0
                    && !f.native.isDocumentEdited && f.text.undoManager?.canUndo == false,
                    "selection-only-no-native-text-dirty-generation-or-Undo")
            }
        }
        await c.check("Unicode-half-open-lines", value: try value("😀\ne\u{301}\nz"), selection: r(0, 3)) { f in
            try await c.events.perform { try f.send(2) }; try await c.drain(f)
            try need(same(f.text.string, "e\u{301}\n😀\nz") && f.text.selectedRange() == r(3, 3)
                && f.edits == 1 && f.proxy.calls == 1, "UTF16-half-open-following-line-excluded")
        }
        await c.check("trailing-empty-line", value: try value("a\n"), selection: r(2)) { f in
            try await c.events.perform { try f.send(1) }; try await c.drain(f)
            try need(same(f.text.string, "\na") && f.text.selectedRange() == r(0) && f.edits == 1,
                     "EOF-empty-line-moves-without-concatenating-bodies")
        }
        let encoded = await Task.detached {
            Data([0xef, 0xbb, 0xbf]) + Data(String(repeating: String(repeating: "x", count: 32_766) + "\r\n", count: 16).utf8)
        }.value
        let crlf = try TextDocumentValue.original(encoded)
        await c.check("CRLF-BOM-owner-full-value-refusal", value: crlf, selection: r(0, crlf.utf16Count)) { f in
            let generation = f.surface.generation, selected = f.text.selectedRange()
            guard case .replace(let edit) = EditorLineCommands.plan(.duplicateSelectedLines, text: crlf.text,
                selection: selected, maximumBytes: TextDocumentValue.maximumBytes) else { throw Failure(stage: "canonical-growth-fits-before-format-preflight") }
            let canonical = (crlf.text as NSString).replacingCharacters(in: edit.range, with: edit.text)
            try need(canonical.utf8.count == 1_048_544 && encoded.count == 524_291,
                     "CRLF-BOM-fixture-exact-size-premise")
            let gate = f.hold(); try await c.events.perform { try f.send(0); try f.send(0) }; try await c.gateEntered(gate)
            await gate.release(); try await c.drain(f)
            try need(f.rejections == [.tooLarge] && f.edits == 0 && f.proxy.calls == 0
                && f.surface.generation == generation && same(f.text.string, crlf.text)
                && f.text.selectedRange() == selected && f.text.undoManager?.canUndo == false
                && f.probe.snapshot.preparations == 1, "encoded-format-refusal-clears-queue-before-native-insertion")
        }
        await c.check("native-delegate-refusal", value: basic, selection: r(0)) { f in
            let generation = f.surface.generation; f.proxy.deny = true
            let gate = f.hold(); try await c.events.perform { try f.send(0); try f.send(2) }; try await c.gateEntered(gate)
            await gate.release(); try await c.drain(f)
            try need(same(f.text.string, "A\nB") && f.text.selectedRange() == r(0) && f.edits == 0
                && f.surface.generation == generation && f.proxy.calls == 1 && f.probe.snapshot.preparations == 1
                && f.text.undoManager?.canUndo == false, "native-veto-has-no-predicted-selection-or-queued-edit")
        }
        await c.check("bounded-rapid-fresh-snapshots", value: try value("a"), selection: r(0)) { f in
            let gate = f.hold()
            try await c.events.perform { for _ in 0..<10 { try f.send(0) } }
            try await c.gateEntered(gate)
            try need(f.surface.lineCommands.stateForVerification.pendingCount == 8, "one-preparation-plus-at-most-eight-pending")
            await gate.release(); try await c.drain(f)
            try need(same(f.text.string, String(repeating: "a\n", count: 9) + "a") && f.text.selectedRange() == r(18)
                && f.edits == 9 && f.proxy.calls == 9 && f.probe.snapshot.preparations == 9,
                "nine-admitted-commands-take-nine-fresh-snapshots")
        }
        await c.check("Find-field-focus-refusal", value: basic, selection: r(0)) { f in
            let generation = f.surface.generation, gate = f.hold()
            try await c.events.perform { try f.send(0); try f.send(0) }; try await c.gateEntered(gate)
            try await c.events.perform { try f.findFocus(); try need(!f.owner.validateUserInterfaceItem(f.items[0]!), "Find-focus-menu-validation-refuses"); try f.send(0) }
            await gate.release(); try await c.drain(f)
            try need(f.edits == 0 && same(f.text.string, "A\nB") && f.surface.generation == generation
                && f.probe.snapshot.preparations == 1, "Find-field-focus-is-not-document-input")
        }
        await c.check("transient-focus-causal", value: basic, selection: r(0)) { try await focusCausal(c, $0, fresh: false) }
        await c.check("fresh-command-after-cancelled-epoch", value: basic, selection: r(0)) { try await focusCausal(c, $0, fresh: true) }
        await c.check("marked-text-discards-held-queue", value: basic, selection: r(0)) { f in
            let gate = f.hold(); try await c.events.perform { try f.send(0); try f.send(0) }; try await c.gateEntered(gate)
            try await c.events.perform { f.text.setMarkedText("Z", selectedRange: r(1), replacementRange: r(0)); try need(f.text.hasMarkedText(), "actual-native-marked-text") }
            let marked = f.text.string, selected = f.text.selectedRange(), generation = f.surface.generation, edits = f.edits
            try need(!f.owner.validateUserInterfaceItem(f.items[0]!), "marked-text-menu-validation-refuses")
            await gate.release(); try await c.drain(f)
            try need(same(f.text.string, marked) && f.text.selectedRange() == selected
                && f.surface.generation == generation && f.edits == edits && f.probe.snapshot.preparations == 1,
                "no-line-edit-or-selection-during-native-composition")
            // Native unmarking may legitimately notify/advance generation.
            try await c.events.perform { f.text.unmarkText() }
        }
        await c.check("same-text-new-generation-stale", value: basic, selection: r(0)) { f in
            let generation = f.surface.generation, gate = f.hold()
            try await c.events.perform { try f.send(0); try f.send(0) }; try await c.gateEntered(gate)
            try await c.events.perform { f.surface.install(basic) }
            try need(f.surface.generation != generation && same(f.text.string, basic.text) && f.text.selectedRange() == r(0),
                     "same-text-install-changes-only-generation-fence")
            let current = f.surface.generation
            await gate.release(); try await c.drain(f)
            try need(f.edits == 0 && f.surface.generation == current && same(f.text.string, basic.text)
                && f.probe.snapshot.preparations == 1, "stale-generation-never-admits-held-command")
        }
        await c.check("changed-selection-stale", value: basic, selection: r(0)) { f in
            let gate = f.hold(); try await c.events.perform { try f.send(0); try f.send(0) }; try await c.gateEntered(gate)
            try await c.events.perform { f.text.setSelectedRange(r(2)) }
            await gate.release(); try await c.drain(f)
            try need(f.edits == 0 && same(f.text.string, basic.text) && f.text.selectedRange() == r(2)
                && f.probe.snapshot.preparations == 1, "changed-selection-preserved-old-queue-cleared")
        }
        await c.check("close-held-task-retains-until-drain", value: basic, selection: r(0)) { f in
            let gate = f.hold(); try await c.events.perform { try f.send(0); try f.send(0) }; try await c.gateEntered(gate)
            try need(f.surface.lineCommands.stateForVerification.pendingCount == 1,
                     "one-queued-command-before-close")
            try await c.events.perform { f.owner.finishClose(); try need(!f.owner.validateUserInterfaceItem(f.items[0]!), "closed-window-retained-menu-refuses"); try f.send(0) }
            try need(f.surface.lineCommands.stateForVerification.hasWorker && f.probe.snapshot.activePreparations == 1
                && f.surface.lineCommands.stateForVerification.pendingCount == 0,
                     "close-retains-actual-cancelled-worker")
            await gate.release(); try await c.drain(f)
            try await wait("actual-editor-close-animation-drained") { !f.native.isVisible }
            // Closing clears the private presentation. A queued command must
            // neither repopulate that view nor create a new native Undo edit.
            try need(f.edits == 0 && f.proxy.calls == 0 && f.text.string.isEmpty
                && f.text.undoManager?.canUndo == false && !f.native.isVisible
                && f.surface.lineCommands.stateForVerification.isClosed
                && f.probe.snapshot.preparations == 1 && f.probe.snapshot.deliveries == 1,
                     "closed-editor-stays-cleared-without-late-native-insertion")
        }
        await c.check("two-window-target-isolation", value: basic, selection: r(0)) { first in
            let gate = first.hold(); try await c.events.perform { try first.send(0); try first.send(0) }; try await c.gateEntered(gate)
            let second = try await c.make("second-target", value: try value("q\nr"), selection: r(0))
            try need(!first.owner.validateUserInterfaceItem(first.items[0]!) && second.owner.validateUserInterfaceItem(second.items[0]!),
                     "actual-key-window-validates-only-own-target")
            try await c.events.perform { try first.send(0); try second.send(0) }
            await gate.release(); try await c.drain(first); try await c.drain(second)
            try need(first.edits == 0 && same(first.text.string, basic.text) && same(second.text.string, "q\nq\nr")
                && second.edits == 1, "retained-other-window-menu-cannot-retarget-edit")
        }
    }

    private static func moveJSONItem(_ c: Context) async throws {
        let draft = #"{"values":["Orion 🧭", 1e800],"keep":true}"#
        let selection = (draft as NSString).range(of: "🧭")
        let expected = #"{"values":[1e800, "Orion 🧭"],"keep":true}"#
        await c.check("native-move-JSON-item-keeps-selection-and-one-Undo", value: try value(draft), selection: selection) { f in
            f.owner.selectLanguage(.json)
            guard let up = UIVerification.menuItem("Edit", "JSON", "Move JSON Item Up"),
                  let down = UIVerification.menuItem("Edit", "JSON", "Move JSON Item Down"),
                  let undo = f.text.undoManager, let upAction = up.action, let downAction = down.action else {
                throw Failure(stage: "JSON item move menus")
            }
            try await c.events.perform { try need(NSApp.sendAction(upAction, to: up.target, from: up), "Move before first item") }
            try await c.drain(f)
            try need(same(f.text.string, draft) && f.text.selectedRange() == selection && !undo.canUndo,
                "First array item stays in place at the boundary")
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(down)
                    && NSApp.sendAction(downAction, to: down.target, from: down), "Move item through the ordinary native menu")
            }
            try await c.drain(f)
            try need(same(f.text.string, expected) && f.text.selectedRange() == (expected as NSString).range(of: "🧭")
                && f.edits == 1 && undo.undoActionName == "Move JSON Item Down", "Native move preserves exact tokens and selection")
            try await c.events.perform { undo.undo() }
            let originalItems = (draft as NSString).range(of: #""Orion 🧭", 1e800"#)
            try need(same(f.text.string, draft) && f.text.selectedRange() == originalItems && !undo.canUndo && undo.canRedo,
                "One Undo restores the exact JSON and selects the native restored range")
            try await c.events.perform { undo.redo() }
            try need(same(f.text.string, expected) && undo.canUndo && !undo.canRedo,
                "Redo restores the exact reordered JSON")
        }
    }

    private static func dockerfileStages(_ c: Context) async throws {
        let dockerfile = [
            "# escape=`", "ARG BASE=alpine", "fRoM --platform=$BUILDPLATFORM `", "# generated comment",
            "    ${BASE}:edge aS Build", "RUN <<-'SCRIPT'", "\tFROM busybox AS here_document", "\tSCRIPT",
            "RUN echo `", "    FROM busybox AS continued_argument", "   FROM scratch",
            "COPY --from=Build /source /result", "FROM build AS final", "CMD [\"tool\"]", "FROM busybox `"
        ].joined(separator: "\n")
        let source = dockerfile as NSString
        let first = source.range(of: "fRoM").location
        let second = source.range(of: "FROM scratch").location
        let final = source.range(of: "FROM build AS final").location
        let unfinished = source.range(of: "FROM busybox `").location
        try need(EditorOpeningSupport.syntax(forFilename: "Dockerfile") == .dockerfile
            && EditorOpeningSupport.syntax(forFilename: "Containerfile") == .dockerfile, "Dockerfile stage language admission")
        await c.check("native-Dockerfile-stages-use-actual-logical-instructions", value: try value(dockerfile), selection: r(first)) { f in
            f.owner.selectLanguage(.dockerfile)
            try await f.presentCurrentSyntax(.dockerfile)
            guard let outline = f.surface.outlinePresentation?.value, let lines = f.surface.lineIndex,
                  let fold = UIVerification.menuItem("View", "Code Folding", "Fold Block"), let action = fold.action else {
                throw Failure(stage: "Dockerfile native outline and fold command")
            }
            try need(outline.entries.map(\.title) == ["Build", "FROM scratch", "final", "FROM"]
                && outline.entries.map(\.offset) == [first, second, final, unfinished]
                && outline.scopes.map(\.end) == [second, final, unfinished]
                && outline.scopes.first?.contentStartsAfterLine == 5,
                "Dockerfile stages follow continuations, aliases, comments and heredoc boundaries")
            let recipe = source.range(of: "RUN <<-").location
            try need(outline.scrolledScopes(at: recipe, onLine: 6).map(\.title) == ["Build"]
                && outline.scrolledScopes(at: lines.starts[4], onLine: 5).isEmpty,
                "Dockerfile scroll context begins after the complete stage header")
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(fold) && NSApp.sendAction(action, to: fold.target, from: fold),
                    "Dockerfile stage folds through the native View menu")
            }
            try need(f.surface.isCodeFolded(on: 3) && f.surface.canFoldLine(11)
                && !f.surface.canFoldLine(15) && same(f.text.string, dockerfile) && f.edits == 0,
                "Dockerfile folding keeps the next stage and leaves the draft untouched")
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-dockerfile-fold.png"))
            }
            guard let symbol = UIVerification.menuItem("Go", "Go to Symbol in This File…"), let jump = symbol.action else {
                throw Failure(stage: "Dockerfile native stage search command")
            }
            let search = f.owner.openSearch
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(symbol) && NSApp.sendAction(jump, to: symbol.target, from: symbol),
                    "Go to Symbol admits named Dockerfile stages")
            }
            try await wait("Dockerfile stage search is ready") { search.window?.isKeyWindow == true && search.query.currentEditor() != nil }
            guard let input = search.query.currentEditor() as? NSTextView else { throw Failure(stage: "Dockerfile stage search field") }
            input.insertText("final", replacementRange: input.selectedRange())
            try await wait("Dockerfile stage search finds the exact alias") {
                !search.isWorking && search.matches.count == 1 && search.matches.first?.range.location == final
            }
            try await c.events.perform { search.activateSelection(nil) }
            try await wait("Dockerfile search jumps to the checked stage") {
                search.window == nil && f.native.isKeyWindow && f.text.selectedRange() == r(final)
            }
            try need(f.surface.isCodeFolded(on: 3) && same(f.text.string, dockerfile), "Jumping to a later stage preserves the earlier fold")
        }

        let references = "# 🧭 Generated stages\nFROM alpine AS Build\nFROM build AS later\nCOPY --from=0 /out /result\n"
        let referenceSource = references as NSString
        let name = NSMaxRange(referenceSource.range(of: "AS Bu")) - 1
        let secondReference = NSMaxRange(referenceSource.range(of: "--from="))
        await c.check("native-docker-stage-references", value: try value(references), selection: r(name)) { f in
            f.owner.selectLanguage(.dockerfile)
            try await f.presentCurrentSyntax(.dockerfile)
            guard let command = UIVerification.menuItem("Go", "Find Docker Stage References…"), let action = command.action else {
                throw Failure(stage: "Docker stage reference command")
            }
            try await c.events.perform {
                try need(f.native.makeFirstResponder(f.text) && !command.isHidden && f.owner.validateUserInterfaceItem(command)
                    && NSApp.sendAction(action, to: command.target, from: command), "Open native Docker stage references")
            }
            try await wait("Show the exact Docker reference choice") { f.native.attachedSheet?.title == "Docker Stage References" }
            guard let content = f.native.attachedSheet?.contentView else { throw Failure(stage: "Docker references choice") }
            let views = UIVerification.viewTree(from: content)
            guard let table = views.compactMap({ $0 as? NSTableView }).first, table.numberOfRows == 2,
                  let go = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Go to Reference" }) else {
                throw Failure(stage: "Docker reference rows")
            }
            try await c.events.perform {
                table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
                go.performClick(nil)
            }
            try await wait("Jump to the numeric Docker stage reference") {
                f.native.attachedSheet == nil && f.text.selectedRange() == r(secondReference)
            }
            try need(same(f.text.string, references) && f.edits == 0, "Finding stage references did not edit or build the draft")
        }

        let literal = "FROM registry.example/share/\\\nimage AS combined\nRUN echo sample"
        let logical = EditorBuildSyntax.prepare(literal, language: .dockerfile, lines: .init(literal), cancelled: { false }).1
        try need(logical.entries.map(\.title) == ["combined"] && logical.scopes.first?.contentStartsAfterLine == 2,
            "Dockerfile preserves spaces as written when joining a continued FROM")
        let many = String(repeating: "FROM scratch\nRUN true\n", count: EditorDocumentOutline.maximumEntries + 1)
        let limited = EditorBuildSyntax.prepare(many, language: .dockerfile, lines: .init(many), cancelled: { false }).1
        try need(limited.availability == .limited && limited.entries.count == EditorDocumentOutline.maximumEntries
            && limited.scopes.count == EditorDocumentOutline.maximumEntries - 1, "Dockerfile outlines respect the stage budget")
    }

    private static func graphQLStructure(_ c: Context) async throws {
        let graphql = [
            "\"\"\"",
            #"🧭 description with escaped \""" and {"#,
            "type Fake { ignored: String }",
            "\"\"\"",
            "# mutation AlsoIgnored { fake }",
            "query Report($limit: Int = 2, $ratio: Float = -1.5e-2) {",
            "    query { fragment }",
            ##"    title(label: "# a string with }")"##,
            "}",
            "type ReportRow { count: Int }",
            "fragment Fields on ReportRow { count }",
            "directive @example on FIELD",
            "extend type Query { report: ReportRow }"
        ].joined(separator: "\n")
        let source = graphql as NSString
        for suffix in ["graphql", "gql", "graphqls"] {
            try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "Report." + suffix) == .graphql
                && EditorOpeningSupport.recommendedTarget(for: suffix) == .traverse, "GraphQL file type admission")
        }
        let emptyBody = "query Report {}"
        let caret = r(emptyBody.utf16.count - 1)
        guard case .replace(let proposal) = EditorIndentation.plan(.newline, text: emptyBody, selection: caret,
            preferences: .fresh, maximumBytes: 4_096, language: .graphql) else { throw Failure(stage: "GraphQL Return") }
        try need(proposal.text == "\n    \n", "GraphQL reuses the configured brace indentation")
        guard case .tokens(let unfinished) = TextSyntax.color("\"partial\r# comment\rtype Item", language: .graphql) else {
            throw Failure(stage: "partial GraphQL text")
        }
        try need(unfinished.map(\.kind) == [.string, .comment, .keyword], "A partial string ends at a line break")

        let offset = NSMaxRange(source.range(of: "-1.5e-2) {"))
        await c.check("native-GraphQL-outline-fold-and-comment", value: try value(graphql), selection: r(offset)) { f in
            f.owner.selectLanguage(.graphql)
            try await f.presentCurrentSyntax(.graphql)
            guard let outline = f.surface.outlinePresentation?.value,
                  let fold = UIVerification.menuItem("View", "Code Folding", "Fold Block"), let action = fold.action,
                  case .tokens(let tokens) = TextSyntax.color(graphql, language: .graphql) else {
                throw Failure(stage: "GraphQL native syntax and outline")
            }
            try need(outline.entries.map(\.title) == ["Report", "ReportRow", "Fields", "example", "Query"]
                && outline.scopes.map(\.entry.title) == ["Report", "ReportRow", "Fields", "Query"]
                && outline.scopes.first?.openingOffset == offset - 1,
                "GraphQL outline keeps top-level named operations, types, fragments and directives")
            let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
            let numbers = tokens.filter { $0.kind == .number }.map { source.substring(with: $0.range) }
            try need(strings.count == 2 && strings.first?.contains("type Fake") == true && numbers == ["2", "-1.5e-2"],
                     "GraphQL literal ranges include block escapes, Unicode, and signed exponents")
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(fold) && NSApp.sendAction(action, to: fold.target, from: fold),
                    "GraphQL fold uses the native View menu")
            }
            try need(f.surface.isCodeFolded(on: 6) && same(f.text.string, graphql) && f.edits == 0,
                     "GraphQL folding preserves the draft")
            f.surface.revealAllCodeBlocks()
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-graphql-structure.png"))
            }
            guard let comment = UIVerification.menuItem("Edit", "Lines", "Toggle Line Comment"), let toggle = comment.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "GraphQL comment command") }
            f.text.setSelectedRange(r(NSMaxRange(source.range(of: "    query "))))
            try await c.events.perform {
                try need(NSApp.sendAction(toggle, to: comment.target, from: comment), "Invoke GraphQL Toggle Line Comment")
            }
            try need(f.text.string.contains("    # query { fragment }") && undo.canUndo, "The native command inserts one hash comment")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, graphql) && !undo.canUndo, "Undo restores the exact GraphQL source")
        }
    }

    private static func hclStructure(_ c: Context) async throws {
        let draft = [
            "terraform {", "  required_version = \">= 1.0\"", "}",
            "/* output \"mask\" { } */",
            #"resource "example_widget" "chart" {"#,
            #"  title = "A ${format("%s", "🧭 { inside }")}" "#,
            "  notes = <<-NOTES", "    - Body {", "    output \"hidden\" {",
            "    NOTES", "  active = true", "}",
            #"output "name" {"#, "  value = example_widget.chart.name", "}"
        ].joined(separator: "\n")
        let source = draft as NSString
        for suffix in ["tf", "tofu", "hcl"] {
            try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "Generated." + suffix) == .hcl
                && EditorOpeningSupport.recommendedTarget(for: suffix) == .traverse, "HCL file type admission")
        }
        let heading = source.range(of: #"resource "example_widget" "chart" {"#)
        let opaque = NSMaxRange(source.range(of: "- Body {"))
        let ordinary = EditorIndentation.plan(.newline, text: draft, selection: r(opaque),
            preferences: .fresh, maximumBytes: 4_096, language: .hcl)
        guard case .replace(let continued) = ordinary else { throw Failure(stage: "HCL heredoc Return") }
        try need(continued.text == "\n    ", "A heredoc brace only continues the existing indentation")
        let empty = #"output "name" {}"#
        guard case .replace(let proposal) = EditorIndentation.plan(.newline, text: empty, selection: r(empty.utf16.count - 1),
            preferences: .fresh, maximumBytes: 4_096, language: .hcl) else { throw Failure(stage: "HCL block Return") }
        try need(proposal.text == "\n    \n", "A real HCL block uses the shared brace indentation")
        await c.check("native-HCL-outline-fold-and-comment", value: try value(draft), selection: r(NSMaxRange(heading))) { f in
            f.owner.selectLanguage(.hcl)
            try await f.presentCurrentSyntax(.hcl)
            guard let outline = f.surface.outlinePresentation?.value,
                  let fold = UIVerification.menuItem("View", "Code Folding", "Fold Block"), let action = fold.action,
                  case .tokens(let tokens) = TextSyntax.color(draft, language: .hcl) else {
                throw Failure(stage: "HCL native syntax and outline")
            }
            try need(outline.entries.map(\.title) == ["terraform", "resource example_widget.chart", "output name"]
                && outline.scopes.map(\.entry.title) == outline.entries.map(\.title), "HCL outline includes the actual block scopes")
            let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
            try need(strings.contains { $0.contains("🧭 { inside }") && $0.hasPrefix("\"A ") }
                && strings.contains { $0.hasPrefix("<<-NOTES") && $0.contains("output \"hidden\"") && $0.hasSuffix("NOTES") },
                "The quoted template and heredoc stay opaque with exact bounds")
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(fold) && NSApp.sendAction(action, to: fold.target, from: fold),
                    "Fold HCL through the native View menu")
            }
            try need(f.surface.isCodeFolded(on: 5) && same(f.text.string, draft) && f.edits == 0,
                "HCL fold keeps the exact source")
            f.surface.revealAllCodeBlocks()
            guard let comment = UIVerification.menuItem("Edit", "Lines", "Toggle Line Comment"), let toggle = comment.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "HCL comment command") }
            f.text.setSelectedRange(r(source.range(of: "active = true").location))
            try await c.events.perform {
                try need(NSApp.sendAction(toggle, to: comment.target, from: comment), "Invoke HCL Toggle Line Comment")
            }
            try need(f.text.string.contains("  # active = true") && undo.canUndo, "HCL uses hash comments")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, draft) && !undo.canUndo, "Undo restores the exact HCL draft")
        }
    }

    private static func stylesheetStructure(_ c: Context) async throws {
        let css = #"""
        /* @media hidden { .masked {} } */
        @media (min-width: 40rem) {
          .folio\{ {
            --tokens: { ignored { nested: yes; } };
            background: url(https://example.invalid/{art}.png);
            color: #123abc;
          }
        }
        """#
        let less = #"""
        @theme: orion;
        .@{theme} {
          // } .false {
          content: "@{theme} { }";
          &:hover { color: red; }
        }
        """#
        let scss = #"""
        $name: orion;
        .#{$name} {
          // } .false {
          content: "Generated #{mix("🧭 { inner }")} text";
          @media (width > 400px) {
            &:hover { color: red; }
          }
        }
        """#
        for (suffix, language, draft, titles) in [
            ("css", TextSyntaxLanguage.css, css, ["@media (min-width: 40rem)", #".folio\{"#]),
            ("less", .less, less, [".@{theme}", "&:hover"]),
            ("scss", .scss, scss, [".#{$name}", "@media (width > 400px)", "&:hover"])
        ] {
            try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "Outline." + suffix) == language,
                     "stylesheet suffix chooses the appropriate language")
            let syntax = TextSyntax.color(draft, language: language)
            let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: language,
                lines: EditorLineIndex(draft), cancelled: { false })
            try need(outline.availability == .ready && outline.entries.map(\.title) == titles
                && outline.scopes.map(\.entry.title) == titles, "\(suffix) rules only come from proven block boundaries")
        }
        let source = scss as NSString
        let inside = NSMaxRange(source.range(of: "🧭 {"))
        let plan = EditorIndentation.plan(.newline, text: scss, selection: r(inside),
            preferences: .fresh, maximumBytes: 4096, language: .scss)
        guard case .replace(let continued) = plan else { throw Failure(stage: "SCSS quoted Return") }
        try need(continued.text == "\n  ", "interpolated string braces never add a block indent")
        let afterOpening = NSMaxRange(source.range(of: ".#{$name} {"))
        await c.check("native-stylesheet-outline-fold-and-comment", value: try value(scss), selection: r(afterOpening)) { f in
            f.owner.selectLanguage(.scss)
            try await f.presentCurrentSyntax(.scss)
            guard let outline = f.surface.outlinePresentation?.value,
                  let fold = UIVerification.menuItem("View", "Code Folding", "Fold Block"), let action = fold.action,
                  case .tokens(let tokens) = TextSyntax.color(scss, language: .scss) else {
                throw Failure(stage: "SCSS native syntax and outline")
            }
            let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
            try need(outline.entries.map(\.title) == [".#{$name}", "@media (width > 400px)", "&:hover"]
                && strings.contains(#""Generated #{mix("🧭 { inner }")} text""#),
                "quoted interpolation is one opaque token and the native outline stays exact")
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(fold) && NSApp.sendAction(action, to: fold.target, from: fold),
                    "Fold a stylesheet through the native View menu")
            }
            try need(f.surface.isCodeFolded(on: 2) && same(f.text.string, scss) && f.edits == 0,
                "SCSS folding keeps the exact draft")
            f.surface.revealAllCodeBlocks()
            guard let comment = UIVerification.menuItem("Edit", "Lines", "Toggle Line Comment"), let toggle = comment.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "SCSS comment command") }
            f.text.setSelectedRange(r(source.range(of: "content:").location))
            try await c.events.perform {
                try need(NSApp.sendAction(toggle, to: comment.target, from: comment), "Invoke SCSS Toggle Line Comment")
            }
            try need(f.text.string.contains("  // content:") && undo.canUndo, "SCSS uses line comments")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, scss) && !undo.canUndo, "Undo restores the exact SCSS draft")
        }
    }

    private static func codeSnippets(_ c: Context) async throws {
        let python = "def run():\n    \n"
        guard let sample = EditorCodeSnippet.available(for: .python).first else { throw Failure(stage: "Python snippet fixture") }
        let target = r(python.utf16.count - 1)
        let tabs = EditorIndentationPreferences.legacy
        guard case .replace(let result) = EditorLineCommands.plan(.insertSnippet(sample, tabs),
            text: python, selection: target, maximumBytes: 1024) else { throw Failure(stage: "Python snippet plan") }
        try need(result.text == "    if condition:\n    \tpass", "Python template uses the current indentation")
        try need(EditorLineCommands.plan(.insertSnippet(sample, tabs), text: python, selection: r(3), maximumBytes: 1024) == .unchanged,
            "A snippet keeps a nonblank line intact")
        let pythonSnippets = EditorCodeSnippet.available(for: .python)
        guard let match = pythonSnippets.first(where: { $0.title.hasPrefix("Match Statement") }),
              let using = pythonSnippets.first(where: { $0.title == "With Statement" }),
              let rust = EditorCodeSnippet.available(for: .rust).first(where: { $0.title == "Match Expression" }),
              let matched = match.insertion(at: r(2), indent: "", preferences: tabs),
              let resource = using.insertion(at: r(0), indent: "", preferences: tabs),
              let arm = rust.insertion(at: r(0), indent: "", preferences: tabs) else {
            throw Failure(stage: "Structured code snippet fixtures")
        }
        try need(matched.text == "match value:\n\tcase _:\n\t\tpass" && matched.selection == r(8, 5)
            && resource.text == "with resource as handle:\n\tpass" && arm.text == "match value {\n\t_ => (),\n}",
            "Nested and sibling snippet lines honor the selected indentation and first field")

        let draft = "func example() {\n    \n}\n/*\n    \n*/\n"
        let expected = "func example() {\n    for item in items {\n      \n    }\n}\n/*\n    \n*/\n"
        let input = draft as NSString
        let caret = r(NSMaxRange(input.range(of: "\n    ")))
        await c.check("native-code-snippet-choice-and-Undo", value: try value(draft), selection: caret) { f in
            f.owner.selectLanguage(.swift)
            try await f.presentCurrentSyntax(.swift)
            f.text.indentationPreferences = .init(columns: 2, insertion: .spaces, continuesIndentation: true)
            guard let item = UIVerification.menuItem("Edit", "Lines", "Insert Code Snippet…"), let action = item.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "native snippet command") }
            let comment = NSMaxRange(input.range(of: "/*\n    "))
            f.text.setSelectedRange(r(comment))
            try need(!f.owner.validateUserInterfaceItem(item), "Snippet is unavailable inside a comment")
            f.text.setSelectedRange(caret)
            @MainActor func open(shortcut: Bool = false) async throws -> NSWindow {
                try await c.events.perform {
                    try need(f.owner.validateUserInterfaceItem(item), "The current code line admits the snippet command")
                    if shortcut {
                        let key = UIVerification.key("i", code: 34, flags: [.command, .option], window: f.native)
                        try need(NSApp.mainMenu?.performKeyEquivalent(with: key) == true, "The snippet shortcut reaches its menu item")
                    } else {
                        try need(NSApp.sendAction(action, to: item.target, from: item), "Invoke the native snippet command")
                    }
                }
                try await wait("The native snippet sheet is visible") { f.native.attachedSheet?.isKeyWindow == true }
                guard let sheet = f.native.attachedSheet else { throw Failure(stage: "native snippet sheet") }
                return sheet
            }
            let cancelled = try await open()
            try await c.events.perform {
                cancelled.sendEvent(UIVerification.key("\u{1b}", code: 53, flags: [], window: cancelled))
            }
            try await wait("Cancel returns to the same editor") { f.native.attachedSheet == nil && f.native.isKeyWindow }
            try need(same(f.text.string, draft) && f.text.selectedRange() == caret && f.edits == 0 && !undo.canUndo,
                "Cancel preserves draft and caret")
            let sheet = try await open(shortcut: true)
            guard let list = UIVerification.nativeTables(in: sheet.contentView).first else { throw Failure(stage: "snippet choice list") }
            try need(list.numberOfRows == 4 && list.selectedRow == 0, "The active language offers the four Swift snippets")
            try await c.events.perform { sheet.sendEvent(UIVerification.key("\u{f701}", code: 125, flags: [], window: sheet)) }
            try need(list.selectedRow == 1, "Down selects the For Loop")
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(sheet, to: evidence.appendingPathComponent("editor-code-snippets.png"))
            }
            try await c.events.perform { sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet)) }
            try await wait("The native snippet edit arrived") { same(f.text.string, expected) && undo.canUndo }
            try need(f.text.selectedRange() == (expected as NSString).range(of: "items") && f.edits == 1,
                "The inserted snippet selects its first field")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, draft) && !undo.canUndo && undo.canRedo, "One Undo reverses the snippet")
            try await c.events.perform { undo.redo() }
            try need(same(f.text.string, expected), "Redo restores the snippet")
            try await c.events.perform { undo.undo(); f.text.setSelectedRange(caret) }
            try await f.presentCurrentSyntax(.swift)
            let handler = try await open()
            guard let choices = UIVerification.nativeTables(in: handler.contentView).first else { throw Failure(stage: "Swift Do / Catch choice") }
            choices.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
            try await c.events.perform { handler.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: handler)) }
            let expectedHandler = "func example() {\n    do {\n      try operation()\n    } catch {\n      \n    }\n}\n/*\n    \n*/\n"
            try await wait("Swift Do / Catch was inserted") { same(f.text.string, expectedHandler) && undo.canUndo }
            try need(f.text.selectedRange() == (expectedHandler as NSString).range(of: "operation"), "Swift selected a body placeholder")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, draft), "One Undo reverses the entire Do / Catch block")
        }

        let pythonDraft = "def run():\n    \n"
        let pythonCaret = r(pythonDraft.utf16.count - 1)
        await c.check("native-python-try-snippet", value: try value(pythonDraft), selection: pythonCaret) { f in
            f.owner.selectLanguage(.python)
            try await f.presentCurrentSyntax(.python)
            f.text.indentationPreferences = .init(columns: 4, insertion: .spaces, continuesIndentation: true)
            guard let item = UIVerification.menuItem("Edit", "Lines", "Insert Code Snippet…"), let action = item.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "Python Try / Except command") }
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(item) && NSApp.sendAction(action, to: item.target, from: item),
                    "Open the Python snippet choices")
            }
            try await wait("Python snippet choices are visible") { f.native.attachedSheet?.isKeyWindow == true }
            guard let sheet = f.native.attachedSheet,
                  let table = UIVerification.nativeTables(in: sheet.contentView).first, table.numberOfRows == 8 else {
                throw Failure(stage: "Python template rows")
            }
            table.selectRowIndexes(IndexSet(integer: 6), byExtendingSelection: false)
            try await c.events.perform { sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet)) }
            let expected = "def run():\n    try:\n        pass\n    except ValueError:\n        pass\n"
            try await wait("Python Try / Except was inserted") { same(f.text.string, expected) && undo.canUndo }
            try need(f.text.selectedRange() == (expected as NSString).range(of: "pass") && f.edits == 1,
                "Python selected its first body placeholder with one edit")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, pythonDraft) && !undo.canUndo, "One Undo reverses the entire Python block")
        }
    }

    private static func vhdlDeclaration(_ c: Context) async throws {
        let draft = """
            entity Pulse is
            end Pulse;
            package Math is
                procedure Reset;
                function Scale(value : integer) return integer;
                function Scale(value : real) return real;
            end Math;
            p : entity work.PuLsE;
            reSET;
            x <= sCaLe(1);
            """
        let text = draft as NSString
        let pulse = r(text.range(of: "PuLsE").location + 2)
        let scale = r(text.range(of: "sCaLe").location + 2)
        await c.check("native-vhdl-declaration", value: try value(draft), selection: pulse) { f in
            f.owner.selectLanguage(.vhdl)
            try await f.presentCurrentSyntax(.vhdl)
            guard let command = NSApp.mainMenu?.item(withTitle: "Go")?.submenu?.items.first(where: {
                $0.action.map(NSStringFromSelector) == "findLocalDeclaration:"
            }), let action = command.action else { throw Failure(stage: "VHDL declaration command") }
            @MainActor func dispatch() throws {
                try need(f.owner.validateUserInterfaceItem(command) && command.title == "Find VHDL Declaration"
                    && NSApp.sendAction(action, to: f.owner, from: command), "Run the VHDL declaration command")
            }
            try await c.events.perform { try dispatch() }
            try await wait("Jump to the mixed-case entity") { f.text.selectedRange() == r(text.range(of: "Pulse").location) }
            try await c.events.perform { f.text.setSelectedRange(scale); try dispatch() }
            try await wait("Offer both VHDL overloads") { f.native.attachedSheet?.isKeyWindow == true }
            guard let sheet = f.native.attachedSheet, let list = UIVerification.nativeTables(in: sheet.contentView).first,
                  list.numberOfRows == 2 else { throw Failure(stage: "Both written VHDL overloads are selectable") }
            list.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            try await c.events.perform { sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet)) }
            let second = r(text.range(of: "Scale(value : real)").location)
            try await wait("Jump to the chosen written overload") { f.text.selectedRange() == second && f.native.attachedSheet == nil }
            try need(f.text.string == draft && f.edits == 0 && f.text.undoManager?.canUndo == false,
                "VHDL declaration navigation leaves the text and Undo unchanged")
        }
    }

    private static func gdScriptEditor(_ c: Context) async throws {
        let draft = "class_name Courier\n\nclass Job:\n\tfunc run():\n\t\tpass\n\n"
        let expected = draft + "static func name() -> void:\n\tpass"
        let initial = r((draft as NSString).range(of: "class Job").location)
        await c.check("native-gdscript-fold-and-snippet", value: try value(draft), selection: initial) { f in
            f.owner.selectLanguage(EditorOpeningSupport.syntax(forFilename: "Courier.gd"))
            try await f.presentCurrentSyntax(.gdScript)
            f.text.indentationPreferences = .legacy
            guard let fold = UIVerification.menuItem("View", "Code Folding", "Fold Block"), let foldAction = fold.action,
                  let snippet = UIVerification.menuItem("Edit", "Lines", "Insert Code Snippet…"), let action = snippet.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "GDScript native editor menu") }
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(fold) && NSApp.sendAction(foldAction, to: fold.target, from: fold),
                    "Fold the current GDScript class")
            }
            try need(f.surface.isCodeFolded(on: 3) && same(f.text.string, draft) && !undo.canUndo, "Folding leaves the draft exact")
            f.surface.revealAllCodeBlocks()
            f.text.setSelectedRange(r(draft.utf16.count))
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(snippet) && NSApp.sendAction(action, to: snippet.target, from: snippet),
                    "Offer GDScript's code snippets")
            }
            try await wait("GDScript template sheet") { f.native.attachedSheet?.isKeyWindow == true }
            guard let sheet = f.native.attachedSheet, let table = UIVerification.nativeTables(in: sheet.contentView).first,
                  table.numberOfRows == 5 else { throw Failure(stage: "GDScript template rows") }
            try await c.events.perform {
                table.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
                sheet.sendEvent(UIVerification.key("\r", code: 36, flags: [], window: sheet))
            }
            try await wait("Insert the GDScript static function") { same(f.text.string, expected) && undo.canUndo }
            try need(f.text.selectedRange() == (expected as NSString).range(of: "name", options: .backwards),
                "Select the generated function name")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, draft) && !undo.canUndo, "One Undo restores the GDScript draft")
        }
    }

    private static func protobufStructure(_ c: Context) async throws {
        let proto = """
        edition = '2023';
        package orion;
        /* message Ignored { 🧭 } */
        message /* declared here */ Report
        {
            message Item { int32 value = 1; }
            enum Mode { MODE_UNSPECIFIED = 0; }
            oneof target {
                Item item = 1;
                string title = 2;
            }
            string label = 3 [json_name = 'message Quoted { text }'];
        }
        service Reports {
            rpc Get(Report) returns (Report);
            rpc List(
                stream Report
            ) returns (stream Report) {
                option deprecated = false;
            }
        }
        """
        let source = proto as NSString
        let offset = NSMaxRange(source.range(of: "oneof target {"))
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "Report.PROTO") == .protobuf
            && EditorOpeningSupport.recommendedTarget(for: "proto") == .traverse, "Protobuf file type admission")
        let emptyBody = "message Report {}"
        guard case .replace(let proposal) = EditorIndentation.plan(.newline, text: emptyBody, selection: r(emptyBody.utf16.count - 1),
            preferences: .fresh, maximumBytes: 4_096, language: .protobuf) else { throw Failure(stage: "Protobuf Return") }
        try need(proposal.text == "\n    \n", "Protobuf uses the shared brace indentation")
        await c.check("native-Protobuf-outline-fold-declaration-and-comment", value: try value(proto), selection: r(offset)) { f in
            f.owner.selectLanguage(.protobuf)
            try await f.presentCurrentSyntax(.protobuf)
            guard let outline = f.surface.outlinePresentation?.value,
                  let fold = UIVerification.menuItem("View", "Code Folding", "Fold Block"), let action = fold.action,
                  case .tokens(let tokens) = TextSyntax.color(proto, language: .protobuf) else {
                throw Failure(stage: "Protobuf native syntax and outline")
            }
            try need(outline.entries.map(\.title) == ["Report", "Item", "Mode", "target", "Reports", "Get", "List"]
                && outline.entries.map(\.depth) == [0, 1, 1, 1, 0, 1, 1]
                && outline.scopes.map(\.entry.title) == ["Report", "Item", "Mode", "target", "Reports", "List"],
                "Protobuf groups verified bodies, ignores comments and strings, and distinguishes RPCs without bodies")
            try need(tokens.filter { $0.kind == .type }.contains { source.substring(with: $0.range) == "int32" }
                && tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
                    == ["'2023'", "'message Quoted { text }'"], "Protobuf scalars and both schema literals have syntax ranges")
            try need(!f.surface.canFoldLine(4) && f.surface.canFoldLine(5)
                && !f.surface.canFoldLine(16) && f.surface.canFoldLine(18), "Each multiline header has one fold control at its brace")
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(fold) && NSApp.sendAction(action, to: fold.target, from: fold),
                    "Protobuf fold uses the native View menu")
            }
            try need(f.surface.isCodeFolded(on: 8) && same(f.text.string, proto) && f.edits == 0,
                     "Protobuf folding preserves the full draft")
            f.surface.revealAllCodeBlocks()
            let use = source.range(of: "Item item")
            f.text.setSelectedRange(r(use.location, 4))
            try await c.events.perform {
                let key = UIVerification.key(String(UnicodeScalar(NSF12FunctionKey)!), code: 111, flags: [], window: f.native)
                try need(NSApp.mainMenu?.performKeyEquivalent(with: key) == true, "Protobuf F12 reaches its local declaration action")
            }
            try await wait("Protobuf use jumps to the nested type declaration") {
                f.text.selectedRange() == r(source.range(of: "message Item").location)
            }
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-protobuf-structure.png"))
            }
            guard let comment = UIVerification.menuItem("Edit", "Lines", "Toggle Line Comment"), let toggle = comment.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "Protobuf comment command") }
            try await c.events.perform {
                try need(NSApp.sendAction(toggle, to: comment.target, from: comment), "Invoke Protobuf Toggle Line Comment")
            }
            try await c.drain(f)
            try need(f.text.string.contains("    // message Item") && undo.canUndo, "The native command inserts a slash comment")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, proto) && !undo.canUndo, "One Undo restores the exact Protobuf source")
        }
    }

    private static func javaStructure(_ c: Context) async throws {
        let java = [
            "public record Report(int width) implements Renderable {",
            "    public Report(int width) {",
            "        this.width = width;",
            "    }",
            "    @Override public String render(",
            "        int size",
            "    ) throws java.io.IOException {",
            #"        String snippet = """ "#,
            #"            { fake() { \""" "#,
            "            Text with 🧭",
            #"            """;"#,
            #"        char mark = '\u03bb';"#,
            #"        String escaped = "\\u007b";"#,
            "        double scale = .5f + 0x1.fp+2;",
            "        long flags = 0b101_001L;",
            "        return snippet;",
            "    }",
            "}",
            "interface Renderable {",
            "    String render(int size) throws java.io.IOException;",
            "}"
        ].joined(separator: "\n")
        let source = java as NSString
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "Report.java") == .java
            && EditorOpeningSupport.recommendedTarget(for: "java") == .traverse, "Java editor admission")
        let escapedStructure = #"class Unsafe \u007b }"#
        try need(TextSyntax.color(escapedStructure, language: .java) == .plain(.escapedJavaStructure),
            "Java escaped bracket must not produce an inexact structural range")
        let offset = NSMaxRange(source.range(of: "IOException {"))
        await c.check("native-Java-text-blocks-method-scopes-and-brace-fold", value: try value(java), selection: r(offset)) { f in
            f.owner.selectLanguage(.java)
            try await f.presentCurrentSyntax(.java)
            guard let outline = f.surface.outlinePresentation?.value, let lines = f.surface.lineIndex,
                  let fold = UIVerification.menuItem("View", "Code Folding", "Fold Block"), let action = fold.action,
                  case .tokens(let tokens) = TextSyntax.color(java, language: .java) else {
                throw Failure(stage: "Java native syntax and outline")
            }
            try need(outline.entries.map(\.title) == ["Report", "Report", "render", "Renderable", "render"]
                && outline.scopes.map(\.entry.title) == ["Report", "Report", "render", "Renderable"]
                && outline.scopes[2].openingOffset == offset - 1
                && outline.scrolledScopes(at: lines.starts[15], onLine: 16).map(\.title) == ["Report", "render"],
                "Records, constructors, multiline methods and abstract interface members have the right scope")
            let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
            let numbers = tokens.filter { $0.kind == .number }.map { source.substring(with: $0.range) }
            try need(strings.contains(where: { $0.contains("{ fake() {") && $0.contains("Text with 🧭") && $0.hasSuffix("\"\"\"") })
                && strings.contains(#"'\u03bb'"#) && strings.contains(#""\\u007b""#)
                && [".5f", "0x1.fp+2", "0b101_001L"].allSatisfy(numbers.contains),
                "Java literals keep exact text-block, character, escaped-backslash, and numeric boundaries")
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(fold)
                    && NSApp.sendAction(action, to: fold.target, from: fold), "Java fold uses the native View menu")
            }
            try need(f.surface.isCodeFolded(on: 7) && same(f.text.string, java) && f.edits == 0
                && f.text.undoManager?.canUndo == false, "Java block fold preserves the original source and Undo")
            f.surface.revealAllCodeBlocks()
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-java-structure.png"))
            }
        }
    }

    private static func kotlinStructure(_ c: Context) async throws {
        let kotlin = [
            "class Atlas {",
            "    /* outer { /* inner } */ still } */",
            "    fun <T> List<T>.render(",
            "        project: T,",
            "    ): List<String?> {",
            #"        val title = "${value("}")}""#,
            "        val raw = $$\"\"\"",
            "            $literal {",
            #"            $${value("}")}"#,
            "            \"\"\"",
            "        return listOf(title + raw)",
            "    }",
            "    fun `friendly name`(): String {",
            #"        return "Orion 🧭""#,
            "    }",
            "    fun expr(): String = run {",
            #"        "Not a declaration body""#,
            "    }",
            "}"
        ].joined(separator: "\n")
        let source = kotlin as NSString
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "Main.kt") == .kotlin
            && EditorOpeningSupport.recommendedTarget(for: "kts") == .traverse
            && EditorOpeningSupport.syntax(for: "kts") == .kotlin, "Kotlin and Gradle script editor admission")
        let offset = NSMaxRange(source.range(of: "List<String?> {"))
        await c.check("native-Kotlin-strings-outline-folds-and-Return", value: try value(kotlin), selection: r(offset)) { f in
            f.owner.selectLanguage(.kotlin)
            try await f.presentCurrentSyntax(.kotlin)
            guard let outline = f.surface.outlinePresentation?.value, let lines = f.surface.lineIndex,
                  let fold = UIVerification.menuItem("View", "Code Folding", "Fold Block"), let action = fold.action,
                  case .tokens(let tokens) = TextSyntax.color(kotlin, language: .kotlin) else {
                throw Failure(stage: "Kotlin native outline and syntax")
            }
            try need(outline.entries.map(\.title) == ["Atlas", "render", "friendly name", "expr"]
                && outline.scopes.map(\.entry.title) == ["Atlas", "render", "friendly name"]
                && outline.scopes[1].openingOffset == offset - 1
                && outline.scrolledScopes(at: lines.starts[10], onLine: 11).map(\.title) == ["Atlas", "render"],
                "Kotlin generic extension function and escaped name have exact bodies; expression functions don't claim lambda bodies")
            let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
            let comments = tokens.filter { $0.kind == .comment }.map { source.substring(with: $0.range) }
            try need(strings.contains(#""${value("}")}""#)
                && strings.contains(where: { $0.hasPrefix("\"\"\"") && $0.contains("$literal {") && $0.hasSuffix("\"\"\"") })
                && comments == ["/* outer { /* inner } */ still } */"], "Literal and nested-comment braces stay opaque")
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(fold)
                    && NSApp.sendAction(action, to: fold.target, from: fold), "Kotlin fold reachable through native View menu")
            }
            try need(f.surface.isCodeFolded(on: 5) && same(f.text.string, kotlin) && f.edits == 0
                && f.text.undoManager?.canUndo == false, "Kotlin fold changes layout without editing")
            f.surface.revealAllCodeBlocks()
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-kotlin.png"))
            }
            let simple = "class Atlas {"
            guard case .replace(let change) = EditorIndentation.plan(.newline, text: simple,
                selection: r(simple.utf16.count), preferences: .fresh, maximumBytes: 4096, language: .kotlin) else {
                throw Failure(stage: "Kotlin automatic indentation")
            }
            try need(change.text == "\n    ", "Kotlin Return respects the existing brace indentation")
        }
    }

    private static func formatJSONBlock(_ c: Context) async throws {
        let prefix = "{\n  \"title\":\"🧭 before\",\n  \"data\":"
        let suffix = "\n  \"draft\": \"unfinished"
        let draft = prefix + #"{"numbers":[1e800,-2.5e+999999999999999],"label":"Atlas 🧭","label":-0}"# + suffix
        let formatted = prefix + """
        {
              "numbers": [
                  1e800,
                  -2.5e+999999999999999
              ],
              "label": "Atlas 🧭",
              "label": -0
          }
        """ + suffix
        let original = (draft as NSString).range(of: "Atlas 🧭")
        let newRange = (formatted as NSString).range(of: "Atlas 🧭")
        let value = try TextDocumentValue.edited(draft, format: .init(bom: false, lineEnding: .lf))
        await c.check("native-format-JSON-block-preserves-unfinished-neighbours", value: value, selection: original) { f in
            f.owner.selectLanguage(.json)
            var fixedIndent = EditorPreferences()
            fixedIndent.matchesFileIndentation = false
            f.owner.applyEditorPreferences(fixedIndent, pointSize: 13)
            guard let item = UIVerification.menuItem("Edit", "JSON", "Format JSON Block"),
                  let action = item.action, let undo = f.text.undoManager else { throw Failure(stage: "JSON block menu") }
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(item)
                    && NSApp.sendAction(action, to: item.target, from: item), "format JSON block with its ordinary menu action")
            }
            try await c.drain(f)
            try need(same(f.text.string, formatted) && f.text.selectedRange() == newRange && f.edits == 1
                && undo.undoActionName == "Format JSON Block", "format only the admitted block, keep indentation and selection")
            try need(EditorJSONFormatting.plan(.enclosingBlock(.fresh), text: formatted, selection: newRange,
                maximumBytes: 4096) == .unchanged, "JSON block format remains idempotent in an incomplete buffer")
            try await c.events.perform { undo.undo() }
            try await c.drain(f)
            try need(same(f.text.string, draft) && f.edits == 2, "Undo restores the original incomplete draft")
        }
        for unrelated in [#""[1,2]""#, "// [1,2]"] {
            try need(EditorJSONFormatting.plan(.enclosingBlock(.fresh), text: unrelated, selection: r(4), maximumBytes: 64)
                == .refused(.noJSONBlock), "Bracket lookalikes in strings and comments stay untouched")
        }
        let malformed = prefix + "[1 2]" + suffix
        let division = NSMaxRange((malformed as NSString).range(of: "[1"))
        let proposed = EditorJSONFormatting.plan(.enclosingBlock(.fresh), text: malformed, selection: r(division), maximumBytes: 4096)
        let issue = grammarIssue(proposed)
        try need(issue?.offset == division && issue?.line == 3 && issue?.marksPreviousCharacter == true && issue?.missingDelimiter == nil,
            "Block format maps the exact issue without admitting a whole-document repair")
    }

    private static func xmlStructure(_ c: Context) async throws {
        let xml = """
        <?xml version="1.0"?>
        <!DOCTYPE root [
          <!-- An opaque subset comment [ -->
          <!ELEMENT root ANY>
        ]>
        <root xmlns:demo="urn:traverse:fixture">
          <?example <not-an-element> ?>
          <!-- <not-an-element> -->
          <demo:block
            id="quoted>value"
          >
            <![CDATA[ <not-an-element> 🧭 ]]>
            <child />
          </demo:block>
          <sibling/>
        </root>
        """
        let source = xml as NSString
        let document = try TextDocumentValue.edited(xml, format: .init(bom: false, lineEnding: .lf))
        await c.check("native-XML-outline-and-folds-retain-the-open-and-close-tags", value: document,
                      selection: r(source.range(of: "<demo:block").location)) { f in
            f.owner.selectLanguage(.xml)
            try await f.presentCurrentSyntax(.xml)
            guard let outline = f.surface.outlinePresentation?.value, let layout = f.text.layoutManager,
                  let container = f.text.textContainer,
                  let lines = f.surface.lineIndex else { throw Failure(stage: "XML native outline and layout") }
            try need(outline.availability == .ready && outline.entries.map(\.title) == ["root", "demo:block", "child", "sibling"]
                && outline.entries.map(\.depth) == [0, 1, 2, 1], "XML outline ignores lexical tag lookalikes")
            let content = source.range(of: "<child").location
            let following = source.range(of: "<sibling").location
            let opening = source.range(of: "\n  >").location + 3
            let closing = source.range(of: "</demo:block>").location
            let position = lines.location(at: content)
            try need(position.map { outline.scrolledScopes(at: content, onLine: $0.line).map(\.title) }
                == ["root", "demo:block"], "XML visible scopes begin after the full opening tag")
            func lineY(_ offset: Int) -> CGFloat {
                layout.ensureLayout(for: container)
                return layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: offset), effectiveRange: nil).minY
            }
            let before = lineY(following)
            try need(f.surface.canFoldLine(9) && f.surface.toggleCodeFold(on: 9)
                && f.text.foldedOpenings == [r(opening, 1)] && lineY(closing) > lineY(opening) && lineY(following) < before,
                "XML fold removes body height and retains both tags")
            let tagCommand = UIVerification.menuItem("Go", "Go to Matching Tag")
                ?? UIVerification.menuItem("Go", "Go to Matching Bracket")
            guard let tagCommand, let action = tagCommand.action else {
                throw Failure(stage: "XML matching tag menu")
            }
            f.text.setSelectedRange(r(source.range(of: "quoted>value").location))
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(tagCommand) && tagCommand.title == "Go to Matching Tag"
                    && NSApp.sendAction(action, to: tagCommand.target, from: tagCommand), "XML matching tag dispatch")
            }
            try need(f.text.selectedRange() == r(closing) && f.surface.isCodeFolded(on: 9),
                "Go to Matching Tag reaches the exact closing tag without unfolding its body")
            try await c.events.perform { try need(NSApp.sendAction(action, to: tagCommand.target, from: tagCommand), "XML return to opening tag") }
            try need(f.text.selectedRange() == r(source.range(of: "<demo:block").location), "Matching closing tag returns to its exact opening")
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-xml-fold.png"))
            }
            let find = f.surface.find
            find.bar.query.stringValue = "<child"
            find.perform(.showFindInterface)
            try await wait("Find indexes the folded XML") { find.matchCount == 1 }
            find.perform(.nextMatch)
            try need(f.text.selectedRange() == source.range(of: "<child") && !f.surface.hasFoldedCode
                && lineY(following) == before && same(f.text.string, xml) && f.edits == 0 && f.text.undoManager?.canUndo == false,
                "XML Find reveals the target without editing its body")
        }
        let fullPair = #"<root xmlns:p="urn:generated"><p:old key="🧭 p:old"><p:old>child</p:old></p:old></root>"#
        let lastName = (fullPair as NSString).range(of: "p:old", options: .backwards)
        await c.check("native-XML-rename-keeps-the-paired-namespace-and-one-Undo", value: try value(fullPair),
                      selection: lastName) { f in
            f.owner.selectLanguage(.xml)
            try await f.presentCurrentSyntax(.xml)
            guard let item = UIVerification.menuItem("Edit", "Rename XML Element…"), let action = item.action,
                  let undo = f.text.undoManager else { throw Failure(stage: "XML rename command") }
            try need(!f.owner.validateUserInterfaceItem(item), "a busy document cannot begin the rename")
            f.owner.update(displayName: "Generated XML", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                           canSave: false, working: false, canReload: false, needsRecovery: false)
            f.disableFileActions()
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(item) && NSApp.sendAction(action, to: item.target, from: item),
                         "open Rename from the closing tag")
            }
            try await wait("XML rename sheet appears") { f.native.attachedSheet?.isKeyWindow == true }
            guard let sheet = f.native.attachedSheet, let content = sheet.contentView else { throw Failure(stage: "XML rename sheet") }
            let controls = UIVerification.viewTree(from: content)
            guard let name = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityLabel() == "Element name" }),
                  let confirm = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Rename" }) else {
                throw Failure(stage: "XML rename native controls")
            }
            try need(name.stringValue == "old" && !confirm.isEnabled, "the initial name and separate namespace prefix are preserved")
            try await c.events.perform {
                name.selectText(nil)
                guard let field = name.currentEditor() as? NSTextView else { throw Failure(stage: "XML rename field editor") }
                field.insertText("q:invalid", replacementRange: field.selectedRange())
            }
            try need(!confirm.isEnabled && same(f.text.string, fullPair), "a changed namespace is refused in the sheet")
            try await c.events.perform {
                guard let field = name.currentEditor() as? NSTextView else { throw Failure(stage: "XML rename field editor") }
                field.selectAll(nil)
                field.insertText("étoile", replacementRange: field.selectedRange())
                try need(confirm.isEnabled, "the XML local name is enabled")
                confirm.performClick(nil)
            }
            let result = #"<root xmlns:p="urn:generated"><p:étoile key="🧭 p:old"><p:old>child</p:old></p:étoile></root>"#
            try await wait("XML rename edits the exact two tags") { f.native.attachedSheet == nil && same(f.text.string, result) }
            let selected = (result as NSString).range(of: "étoile", options: .backwards)
            try need(f.text.selectedRange() == selected && f.edits == 1 && undo.undoActionName == "Rename XML Element",
                     "selection stays on the closing tag and attributes and nested matches are unchanged")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, fullPair) && !undo.canUndo && undo.canRedo, "one Undo restores both qualified tag names")
            try await f.presentCurrentSyntax(.xml)
            f.text.setSelectedRange((fullPair as NSString).range(of: "child"))
            try need(!f.owner.validateUserInterfaceItem(item), "a selection in element content cannot rename a tag")
        }
        let unfinished = "<root>\n<valid>\n<child/>\n</valid>\n<Item>🧭\n</item>\n</root>"
        let wrongTag = (unfinished as NSString).range(of: "</item>")
        let invalid = try TextDocumentValue.edited(unfinished, format: .init(bom: false, lineEnding: .lf))
        await c.check("native-XML-tag-issues-share-live-and-explicit-navigation", value: invalid, selection: r(0)) { f in
            f.owner.selectLanguage(.xml)
            try await f.presentCurrentSyntax(.xml)
            guard let next = UIVerification.menuItem("Go", "Next Issue"), let nextAction = next.action,
                  let check = UIVerification.menuItem("Edit", "Check XML Tags"), let checkAction = check.action else {
                throw Failure(stage: "XML tag issue commands")
            }
            try need(f.surface.issues.first?.offset == wrongTag.location && f.surface.issues.first?.line == 6
                && f.text.diagnosticRanges == [r(wrongTag.location, 1)] && !check.isHidden,
                "The live XML issue is on the actual closing tag")
            try await c.events.perform { try need(NSApp.sendAction(nextAction, to: next.target, from: next), "F8 issue destination") }
            try need(f.text.selectedRange() == r(wrongTag.location) && f.owner.navigationStatus.contains("</Item>"),
                "The issue names the matching tag and moves to the Unicode-safe position")
            var preferences = EditorPreferences()
            preferences.showsLiveSyntaxIssues = false
            f.owner.applyEditorPreferences(preferences, pointSize: 19.5)
            try need(f.surface.issues.isEmpty && !f.owner.validateUserInterfaceItem(next)
                && f.owner.validateUserInterfaceItem(check), "Turning off automatic issues keeps explicit checking available")
            try await c.events.perform { try need(NSApp.sendAction(checkAction, to: check.target, from: check), "Check XML Tags") }
            try need(f.surface.issues.count == 1 && f.edits == 0 && f.text.undoManager?.canUndo == false,
                "Explicit tag checking uses the same diagnostic and does not edit")
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-xml-issue.png"))
            }
            try await c.events.perform { f.text.insertText("</Item>", replacementRange: wrongTag) }
            try await f.presentCurrentSyntax(.xml)
            try need(f.surface.issues.isEmpty && f.text.diagnosticRanges.isEmpty && f.edits == 1,
                "A real text change retires both the live and checked issue")
            try await c.events.perform {
                try need(NSApp.sendAction(checkAction, to: check.target, from: check), "Check balanced tags")
            }
            try need(f.owner.navigationStatus.contains("No unmatched XML tags") && f.edits == 1,
                "The finished sample has matching tags")
        }
        let partial = EditorDocumentOutline.prepare(text: unfinished, syntax: TextSyntax.color(unfinished, language: .xml),
            language: .xml, lines: EditorLineIndex(unfinished), cancelled: { false })
        try need(partial.availability == .limited && partial.scopes.map(\.entry.title) == ["valid"]
            && partial.diagnostic?.offset == wrongTag.location && partial.diagnostic?.xmlClosingTag == nil,
            "Mismatched XML keeps the independently paired section without folding across an unconfirmed tag")
        let draft = "<root xmlns:p=\"urn:generated\">\n  <p:row note=\">\">🧭\n    "
        let opener = (draft as NSString).range(of: "<p:row").location
        await c.check("native-XML-missing-closer-menu-and-fix-use-one-Undo", value: try value(draft), selection: r(opener)) { f in
            f.owner.selectLanguage(.xml)
            try await f.presentCurrentSyntax(.xml)
            f.owner.update(displayName: "Generated XML", dirty: false, status: "", documentFormat: f.surface.documentFormat,
                           canSave: false, working: false, canReload: false, needsRecovery: false)
            f.disableFileActions()
            guard let item = UIVerification.menuItem("Edit", "Insert Missing XML End Tag"), let action = item.action,
                  let root = f.native.contentView, let undo = f.text.undoManager,
                  let fix = UIVerification.viewTree(from: root).compactMap({ $0 as? NSButton })
                    .first(where: { $0.accessibilityIdentifier() == "editor-repair-issue" }) else {
                throw Failure(stage: "XML closing tag commands")
            }
            try need(f.surface.issues.first?.xmlClosingTag?.name == "p:row", "XML diagnostic binds the closing name")
            try need(!fix.isHidden, "XML issue exposes Fix at its opener")
            try need(f.owner.validateUserInterfaceItem(item), "XML Edit menu enables the same repair")
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-xml-close-tag.png"))
            }
            let closed = String(draft.dropLast(4)) + "  </p:row>"
            try await c.events.perform { fix.performClick(nil) }
            try await wait("XML issue Fix inserts the inner qualified tag") { same(f.text.string, closed) }
            try need(f.edits == 1 && undo.undoActionName == "Insert Missing XML End Tag", "XML close is one native edit")
            try await c.events.perform { undo.undo() }
            try need(same(f.text.string, draft) && !undo.canUndo, "native Undo restores the exact XML draft")
            try await f.presentCurrentSyntax(.xml)
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(item) && NSApp.sendAction(action, to: item.target, from: item),
                    "the XML Edit command uses the same verified repair")
            }
            try await wait("XML Edit command inserts the same end tag") { same(f.text.string, closed) }
        }
        for tail in ["<!-- unclosed", "<![CDATA[incomplete", "<", "&amp"] {
            let ambiguous = "<root>" + tail
            let outline = EditorDocumentOutline.prepare(text: ambiguous, syntax: TextSyntax.color(ambiguous, language: .xml),
                language: .xml, lines: EditorLineIndex(ambiguous), cancelled: { false })
            try need(outline.diagnostic?.xmlClosingTag == nil, "A trailing partial XML construct must not offer an end tag")
        }
        let longClosing = "<root></root" + String(repeating: " ", count: 257) + ">"
        let bounded = EditorDocumentOutline.prepare(text: longClosing, syntax: TextSyntax.color(longClosing, language: .xml),
            language: .xml, lines: EditorLineIndex(longClosing), cancelled: { false })
        try need(bounded.availability == .limited && bounded.diagnostic == nil,
            "The bounded outline defers unusually long closing tags without reporting a false mismatch")
        let markup = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!-- <!DOCTYPE this-is-a-comment> -->
        <root><![CDATA[<!DOCTYPE this-is-data>]]>&amp;</root>
        """
        let valid = try TextDocumentValue.edited(markup, format: .init(bom: false, lineEnding: .lf))
        await c.check("native-XML-syntax-accepts-opaque-markup-without-reading-resources", value: valid, selection: r(0)) { f in
            f.owner.selectLanguage(.xml)
            guard let check = UIVerification.menuItem("Edit", "Check XML Syntax"), let action = check.action else {
                throw Failure(stage: "XML syntax menu item")
            }
            try await c.events.perform {
                try need(f.owner.validateUserInterfaceItem(check) && NSApp.sendAction(action, to: check.target, from: check),
                         "Invoke the native XML syntax check")
            }
            try await wait("XML syntax success") { f.owner.navigationStatus.contains("XML syntax check found no issues") }
            try need(same(f.text.string, markup) && f.surface.issues.isEmpty && f.edits == 0 && f.text.undoManager?.canUndo == false,
                     "A valid XML check only reports its result")
        }
        let brokenAttribute = "<root>\n  <item label=\"é🧭\" value=unquoted/>\n</root>"
        let target = (brokenAttribute as NSString).range(of: "unquoted").location
        let attributeDraft = try TextDocumentValue.edited(brokenAttribute, format: .init(bom: false, lineEnding: .lf))
        await c.check("native-XML-syntax-marks-a-malformed-attribute-after-Unicode", value: attributeDraft, selection: r(0)) { f in
            f.owner.selectLanguage(.xml)
            try await f.presentCurrentSyntax(.xml)
            try need(f.surface.issues.isEmpty, "Pair checks do not claim to evaluate attributes")
            guard let content = f.native.contentView,
                  let check = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton })
                    .first(where: { $0.accessibilityIdentifier() == "editor-check-xml" }),
                  check.toolTip == "Check XML Syntax", !check.isHiddenOrHasHiddenAncestor else {
                throw Failure(stage: "XML attribute syntax toolbar")
            }
            try await c.events.perform { check.performClick(nil) }
            try await wait("XML attribute issue is published") { f.surface.issues.count == 1 }
            try need(f.surface.issues.first?.offset == target && f.surface.issues.first?.line == 2
                     && f.text.selectedRange() == r(target) && f.text.diagnosticRanges == [r(target, 1)]
                     && f.owner.navigationStatus.contains("quoted value") && same(f.text.string, brokenAttribute)
                     && f.edits == 0 && f.text.undoManager?.canUndo == false,
                     "The native check navigates to the UTF-16 attribute location without editing")
            if let evidence = c.evidenceDirectory {
                try await UIVerification.snapshot(f.native, to: evidence.appendingPathComponent("editor-xml-syntax.png"))
            }
        }
        if case .unavailable(let message) = try EditorXMLCheck.check(xml) {
            try need(message.contains("DTD"), "A real document type bypasses the XML syntax parser")
        } else { throw Failure(stage: "XML syntax must not process a document type") }
        let differentEncoding = #"<?xml version="1.0" encoding="UTF-16"?><root/>"#
        if case .unavailable(let message) = try EditorXMLCheck.check(differentEncoding) {
            try need(message.contains("UTF-8 draft"), "The XML check observes the captured encoding")
        } else { throw Failure(stage: "Unexpected XML encoding reached parser") }
        let wideXML = "<?xml version=\"1.0\" encoding=\"UTF-32\"?>\r\n<root>🧭</root>\r\n"
        guard let wideBytes = wideXML.data(using: .utf32LittleEndian) else { throw Failure(stage: "Generated UTF-32 bytes") }
        let wideDraft = try TextDocumentValue.originalLocal(Data([0xff, 0xfe, 0, 0]) + wideBytes)
        await c.check("native-UTF32-editor-footer-and-XML-check", value: wideDraft, selection: r(0)) { f in
            f.owner.selectLanguage(.xml)
            f.owner.update(displayName: "Generated UTF-32.xml", dirty: false, status: "Ready",
                documentFormat: f.surface.documentFormat, canSave: false, working: false, canReload: false, needsRecovery: false)
            guard let view = f.native.contentView else { throw Failure(stage: "Generated UTF-32 editor content") }
            let buttons = UIVerification.viewTree(from: view).compactMap { $0 as? NSButton }
            guard let format = buttons.first(where: { $0.accessibilityIdentifier() == "editor-line-endings" }),
                  let check = buttons.first(where: { $0.accessibilityIdentifier() == "editor-check-xml" }) else {
                throw Failure(stage: "UTF-32 editor tools")
            }
            try need(format.title == "UTF-32 LE BOM · CRLF", "The footer should report the original UTF-32 format")
            try await c.events.perform { check.performClick(nil) }
            try await wait("The declared UTF-32 XML is checked") { f.owner.navigationStatus.hasSuffix("check found no issues.") }
            let size = try EditorTextStatistics.measure(f.text.string, format: f.surface.documentFormat, selected: [])
            try need(f.surface.issues.isEmpty && same(f.text.string, wideDraft.text) && f.edits == 0
                && size.document.bytes == wideDraft.encoded.count, "XML checking and statistics preserve the UTF-32 draft")
        }
        let appleDeclaration = """
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
        "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        """
        let plist = "<?xml version=\"1.0\"?>\n" + appleDeclaration + "\n<plist version=\"1.0\"><array><string>🧭</string></array></plist>"
        await c.check("native-checks-the-standard-Apple-property-list-declaration", value: try value(plist), selection: r(0)) { f in
            f.owner.selectLanguage(.xml)
            f.owner.update(displayName: "Generated Preferences.plist", dirty: false, status: "Ready",
                documentFormat: f.surface.documentFormat, canSave: false, working: false, canReload: false, needsRecovery: false)
            guard let content = f.native.contentView,
                  let check = UIVerification.viewTree(from: content).compactMap({ $0 as? NSButton })
                    .first(where: { $0.accessibilityIdentifier() == "editor-check-xml" }),
                  check.toolTip == "Check Property List", !check.isHiddenOrHasHiddenAncestor else {
                throw Failure(stage: "known property list check toolbar")
            }
            try await c.events.perform { check.performClick(nil) }
            try await wait("Valid plist report") { f.owner.navigationStatus == "Property list check found no issues." }
            try need(same(f.text.string, plist) && f.surface.issues.isEmpty && f.edits == 0,
                "Checking preserves the original declaration and UTF-16 text")
        }
        let badPlist = appleDeclaration + "\n<plist version=\"1.0\">\n<dict><key>🧭</key>\n</dict>\n</plist>"
        await c.check("native-property-list-missing-value-jumps-to-source-line", value: try value(badPlist), selection: r(0)) { f in
            f.owner.selectLanguage(.xml)
            guard let menu = UIVerification.menuItem("Edit", "Check Property List"), let action = menu.action else {
                throw Failure(stage: "invalid property list check menu")
            }
            try await c.events.perform { try need(NSApp.sendAction(action, to: menu.target, from: menu), "Check dictionary values") }
            try await wait("Missing property-list value is reported") { f.surface.issues.count == 1 }
            let lineStart = (badPlist as NSString).range(of: "</dict>").location
            try need(f.surface.issues.first?.line == 5 && f.text.selectedRange() == r(lineStart)
                && f.owner.navigationStatus.contains("Add a value") && same(f.text.string, badPlist)
                && f.edits == 0 && f.text.undoManager?.canUndo == false,
                "The original Unicode line and draft remain accurate after the multiline declaration")
        }
        let foreignDeclaration = #"<!DOCTYPE plist SYSTEM "urn:example:plist">"# + "\n<plist version=\"1.0\"><array/></plist>"
        if case .unavailable = try EditorXMLCheck.check(foreignDeclaration, propertyList: true) { }
        else { throw Failure(stage: "Unexpected document type reached the property list reader") }
        if case .checked(let issues, _) = try EditorXMLCheck.check("<dict/>", propertyList: true) {
            try need(issues.first?.message.contains("root") == true, "An XML dictionary without the plist root is reported")
        } else { throw Failure(stage: "Missing explicit property list wrapper") }
        try need(["plist", "stringsdict", "entitlements", "xib", "storyboard", "xcprivacy", "xhtml", "svg"].allSatisfy {
            TextSyntaxLanguage.inferred(extension: $0) == .xml
        }, "XML source extensions infer markup without changing unrelated file opening")
    }

    private static func comparedChangePlans() throws {
        let head = "a\nCafé\nrepeat\nrepeat\n"
        let draft = "insert\n" + head
        try need(try EditorTextComparison.committedLine(3, in: draft, comparedWith: head, cancelled: { false }) == .exact(2),
                 "line-origin-proves-shifted-exact-Unicode")
        try need(try EditorTextComparison.committedLine(1, in: draft, comparedWith: head, cancelled: { false }) == .changed,
                 "line-origin-refuses-insertions")
        try need(try EditorTextComparison.committedLine(4, in: draft, comparedWith: head, cancelled: { false }) == .ambiguous
            && EditorTextComparison.committedLine(3, in: head, comparedWith: head, cancelled: { false }) == .exact(3),
            "line-origin-distinguishes-duplicate-candidates-from-an-identical-snapshot")
        let target = EditorBufferIdentity(document: UUID(), generation: UUID())
        let format = TextDocumentFormat(bom: true, lineEnding: .crlf)
        func plan(_ left: String, _ right: String, whitespace: EditorComparisonWhitespace = .exact) throws -> EditorComparisonPlan {
            try EditorTextComparison.prepare(.init(baseline: left, current: right, format: format,
                language: .plain, currentEditor: target), whitespace: whitespace, cancelled: { false })
        }
        func apply(_ edit: EditorComparisonApplication, in text: String) throws -> String {
            guard edit.editor == target, case .replace(let replacement) = EditorLineCommands.plan(.applyComparedChange(edit),
                text: text, selection: r(0), maximumBytes: 16_384) else { throw Failure(stage: "compared-change-replacement") }
            return (text as NSString).replacingCharacters(in: replacement.range, with: replacement.text)
        }
        for (left, right) in [("head\nCafé 🧭\ntail\n", "head\ntail\n"),
                              ("head\ntail\n", "head\nextra\ntail\n"),
                              ("a🧭\n", "a🧭"), ("a🧭", "a🧭\n"), ("", "one"), ("one", "")] {
            let comparison = try plan(left, right)
            guard let edit = comparison.application(of: 0, to: .current) else { throw Failure(stage: "compared-change-eligible-range") }
            try need(same(try apply(edit, in: right), left) && comparison.current.format == format,
                "compared-change-insertion-deletion-grapheme-and-trailing-line")
            try need(comparison.application(of: 0, to: .before) == nil, "compared-change-read-only-side-refuses")
            try need(EditorLineCommands.plan(.applyComparedChange(edit), text: "new draft\n" + right, selection: r(0),
                maximumBytes: 16_384) == .refused(.invalidSelection), "compared-change-stale-source-refuses")
        }
        let before = "first changed\ncommon\nkeep\nsecond changed\n", after = "first draft\ncommon\nkeep\nsecond draft\n"
        let multiple = try plan(before, after)
        guard multiple.changes.count == 2, let selected = multiple.application(of: 0, to: .current) else {
            throw Failure(stage: "compared-change-multiple-hunks")
        }
        try need(try apply(selected, in: after) == "first changed\ncommon\nkeep\nsecond draft\n", "compared-change-leaves-other-hunk")
        let ignored = try plan(before, after, whitespace: .trailing)
        let grouped = try plan(String(repeating: "a\n", count: 1_100), String(repeating: "b\n", count: 1_100))
        try need(ignored.application(of: 0, to: .current) == nil && grouped.grouped
            && grouped.application(of: 0, to: .current) == nil, "compared-change-refuses-normalized-or-grouped-review")
    }

    private static func verifyDraftChangeOrigins() throws {
        let format = TextDocumentFormat(bom: true, lineEnding: .crlf)
        let opened = "chef: Café\nunique one\ncount: 1\nunique two\nplace: here\nunique three\nowner: A\n"
        let draft = "chef: Café\nunique one\ncount: 1\nunique two\nplace: draft 🧭\nunique three\nowner: B\n"
        let original = "chef: Café\nunique one\ncount: 500\nunique two\nplace: server\nunique three\nowner: B\n"
        let target = EditorBufferIdentity(document: UUID(), generation: UUID())
        let capture = try EditorComparisonCapture(left: .init(text: original, format: format, language: .plain),
            right: .init(text: draft, format: format, language: .plain, editor: target),
            openedOriginal: .edited(opened, format: format))
        let plan = try EditorTextComparison.prepare(capture, cancelled: { false })
        guard case .regions(let ranges) = plan.draftChanges else { throw Failure(stage: "draft-change-origin-regions") }
        try need(ranges.map(\.origin) == [.draftOnly, .originalOnly, .bothChanged, .sameChange],
            "draft-change-origins-distinguish-opened-bytes")
        try need(plan.changes.compactMap(plan.draftChangeOrigin(for:)) == [.draftOnly, .originalOnly, .bothChanged],
            "draft-change-origins-map-exact-hunks")
        try need(plan.before.format == format && plan.current.format == format && plan.application(of: 1, to: .current)?.editor == target
            && plan.application(of: 1, to: .before) == nil, "draft-change-origins-retain-local-only-comparison-edit")
        let filtered = try EditorTextComparison.realign(plan, whitespace: .spacing, cancelled: { false })
        try need(filtered.draftChanges == plan.draftChanges && filtered.changes.allSatisfy { filtered.draftChangeOrigin(for: $0) == nil },
            "draft-change-origins-never-annotate-whitespace-alignment")
        try need(filtered.originalChangesForDraft == nil && filtered.applicationOfOriginalOnlyChanges(cancelled: { false }) == nil,
            "draft-application-requires-exact-comparison")
        try need(plan.originalChangesForDraft?.count == 1 && plan.originalChangesForDraft?.conflicts == 1,
            "draft-application-counts-independent-and-conflicting-regions")
        guard let conflict = plan.conflictRegion(at: 2), let opening = plan.openedVersion,
              let choice = EditorComparisonWindow.makeDraftConflictChoice(plan, at: 2),
              let view = choice.contentForVerification,
              let edit = plan.useOriginalInConflict(at: 2), edit.kind == .originalConflict,
              case .replace(let replacement) = EditorLineCommands.plan(.applyComparedChange(edit),
                text: draft, selection: r(0), maximumBytes: 256 << 10) else { throw Failure(stage: "checked-draft-conflict") }
        let visible = UIVerification.viewTree(from: view).compactMap { ($0 as? NSTextField)?.stringValue }
        try need((opening.text as NSString).substring(with: conflict.opened) == "place: here\n"
            && visible.contains("At Opening") && visible.contains("place: server") && visible.contains("place: draft 🧭"),
            "draft-conflict-review-shows-all-three-exact-excerpts")
        let chosen = (draft as NSString).replacingCharacters(in: replacement.range, with: replacement.text)
        let expected = draft.replacingOccurrences(of: "place: draft 🧭", with: "place: server")
        try need(try TextDocumentValue.edited(chosen, format: format).encoded == TextDocumentValue.edited(expected, format: format).encoded,
            "draft-conflict-edits-one-whole-region-and-preserves-separate-changes")
        try need(edit.editor == target && plan.useOriginalInConflict(at: 0) == nil && plan.useOriginalInConflict(at: 1) == nil
            && filtered.useOriginalInConflict(at: 0) == nil && EditorLineCommands.plan(.applyComparedChange(edit),
                text: draft + "late change", selection: r(0), maximumBytes: 256 << 10) == .refused(.invalidSelection),
            "draft-conflict-refuses-nonconflict-normalized-or-stale-text")

        func apply(_ comparison: EditorComparisonPlan, to text: String) throws -> TextDocumentValue {
            guard let change = comparison.applicationOfOriginalOnlyChanges(cancelled: { false }), change.kind == .originalOnly,
                  change.editor == target, case .replace(let replacement) = EditorLineCommands.plan(.applyComparedChange(change),
                    text: text, selection: r(0), maximumBytes: 256 << 10) else {
                throw Failure(stage: "draft-application-build-and-admit")
            }
            let merged = (text as NSString).replacingCharacters(in: replacement.range, with: replacement.text)
            return try TextDocumentValue.edited(merged, format: format)
        }
        let combined = draft.replacingOccurrences(of: "count: 1", with: "count: 500")
        try need(try apply(plan, to: draft).encoded == TextDocumentValue.edited(combined, format: format).encoded,
            "draft-application-preserves-bom-crlf-nfc-and-competing-edits")
        try need(plan.applicationOfOriginalOnlyChanges(cancelled: { true }) == nil, "draft-application-cancellation")
        if let edit = plan.applicationOfOriginalOnlyChanges(cancelled: { false }) {
            let differentBytes = draft.replacingOccurrences(of: "Café", with: "Café", options: .literal)
            try need(EditorLineCommands.plan(.applyComparedChange(edit), text: differentBytes, selection: r(0),
                maximumBytes: 256 << 10) == .refused(.invalidSelection), "draft-application-refuses-different-utf16")
        }

        let baseTwo = "start\nold first\nshared anchor one\nold conflict\nshared anchor two\nold final"
        let remoteTwo = "start\nnew first 🧭\nshared anchor one\nserver conflict\nshared anchor two\n"
        let localTwo = "start\nold first\nshared anchor one\nlocal conflict\nshared anchor two\nold final"
        let multiple = try EditorTextComparison.prepare(.init(
            left: .init(text: remoteTwo, format: format, language: .plain),
            right: .init(text: localTwo, format: format, language: .plain, editor: target),
            openedOriginal: .edited(baseTwo, format: format)), cancelled: { false })
        let expectedTwo = "start\nnew first 🧭\nshared anchor one\nlocal conflict\nshared anchor two\n"
        try need(multiple.originalChangesForDraft?.count == 2 && multiple.originalChangesForDraft?.conflicts == 1,
            "draft-application-combines-two-disjoint-original-regions")
        try need(try apply(multiple, to: localTwo).encoded == TextDocumentValue.edited(expectedTwo, format: format).encoded,
            "draft-application-single-edit-preserves-interleaved-conflict-and-applies-final-deletion")
        let removed = try EditorTextComparison.prepare(.init(
            left: .init(text: "header\ntail\n", format: format, language: .plain),
            right: .init(text: "header\nchanged local\ntail\n", format: format, language: .plain, editor: target),
            openedOriginal: .edited("header\nold region\ntail\n", format: format)), cancelled: { false })
        try need(removed.useOriginalInConflict(at: 0)?.sourceRange.length == 0
            && removed.useOriginalInConflict(at: 0)?.targetRange.length == "changed local\n".utf16.count,
            "draft-conflict-admits-a-checked-deletion")

        func compare(_ before: String, _ remote: String, _ local: String,
                     remoteFormat: TextDocumentFormat? = nil) throws -> EditorDraftChanges? {
            try EditorTextComparison.prepare(.init(left: .init(text: remote, format: remoteFormat ?? format, language: .plain),
                right: .init(text: local, format: format, language: .plain), openedOriginal: .edited(before, format: format)),
                cancelled: { false }).draftChanges
        }
        let repeated = try compare("repeat\nrepeat\ntail", "new\nrepeat\ntail", "repeat\ntail")
        guard case .regions(let repeatedRanges) = repeated else { throw Failure(stage: "draft-change-repeated-lines") }
        try need(repeatedRanges.map(\.origin) == [.bothChanged], "draft-change-origins-keep-repeated-lines-together")
        try need(try compare("a\nb\n", "b\na\n", "a\nb\n") == .reorderedLines,
            "draft-change-origin-refuses-reordered-anchors")
        try need(try compare("a\n", "a\n", "a\n", remoteFormat: .init(bom: false, lineEnding: .lf)) == .differentFormat,
            "draft-change-origin-withholds-format-change")
        try need(try compare("a\n", String(repeating: "a\n", count: 4_096), "a\n") == .inputLimit,
            "draft-change-origin-retains-bounded-line-count")
    }

    private static func admittedRoot() async throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"] else { throw Failure(stage: "explicit-generated-root") }
        let root = URL(fileURLWithPath: raw)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        try need(root.resolvingSymlinksInPath() == root
            && root.deletingLastPathComponent() == repo.appendingPathComponent(".build/traverse-development")
            && UUID(uuidString: root.lastPathComponent)?.uuidString == root.lastPathComponent
            && Bundle.main.bundleIdentifier == "local.macexplorer.development"
            && Bundle.main.bundleURL == repo.appendingPathComponent(".build/xcode/Build/Products/Debug/Mac Explorer.app")
            && ProcessInfo.processInfo.arguments.contains("--verify-ui")
            && ProcessInfo.processInfo.arguments.filter({ $0.hasPrefix("--check-") }) == ["--check-editor-line-commands"],
            "generated-root-bundle-and-exact-entry")
        let admitted = try await Task.detached {
            guard root.resolvingSymlinksInPath() == root else { return false }
            func metadata(_ name: String) throws -> [String: Any]? {
                let url = root.appendingPathComponent(name)
                guard url.resolvingSymlinksInPath() == url,
                      let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber,
                      size.intValue <= 8192 else { return nil }
                return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            }
            guard let marker = try metadata("reservation.json") else { return false }
            return marker["packet"] as? String == "traverse-development-v1" && marker["action"] as? String == "native-editor-line-commands"
        }.value
        try need(admitted, "exact-generated-native-editor-action")
        return root
    }
    private static func verifyComponentSyntaxModel() throws {
        func tokens(_ text: String, language: TextSyntaxLanguage) throws -> [(String, TextSyntaxToken.Kind)] {
            guard case .tokens(let values) = TextSyntax.color(text, language: language) else {
                throw Failure(stage: "component-syntax-token-result")
            }
            let source = text as NSString
            try need(values.allSatisfy { $0.range.location >= 0 && NSMaxRange($0.range) <= source.length },
                "component-syntax-utf16-ranges")
            try need(zip(values, values.dropFirst()).allSatisfy { NSMaxRange($0.0.range) <= $0.1.range.location },
                "component-syntax-ordered-ranges")
            return values.map { (source.substring(with: $0.range), $0.kind) }
        }
        let astro = "\u{feff}---\r\nconst title = \"café 👩‍🔧\"\r\n---\r\n<Panel title={title} />\r\n"
        let styledAstro = try tokens(astro, language: .astro)
        try need(styledAstro.contains { $0.0 == "const" && $0.1 == .keyword }
            && styledAstro.contains { $0.0 == "Panel" && $0.1 == .keyword }
            && styledAstro.filter { $0.0 == "---" && $0.1 == .punctuation }.count == 2, "astro-fence-and-markup")

        let vue = """
            <!-- <script>const ignored = 0</script> -->
            <script setup lang="ts">abstract class Model {}</script>
            <script src="other.ts" />
            <template><Counter :count="1" /></template>
            <script lang="alien">const opaque = 7</script>
            """
        let styledVue = try tokens(vue, language: .vue)
        try need(styledVue.contains { $0.0 == "abstract" && $0.1 == .keyword }
            && styledVue.contains { $0.0 == "Counter" && $0.1 == .keyword }
            && !styledVue.contains { $0.0 == "const" && $0.1 == .keyword }, "vue-typed-block-and-opaque-regions")

        let svelte = """
            <script lang=ts>interface Entry { value: string }</script>
            <button class:active={chosen}>Open</button>
            <style>.card { color: red; }</style>
            """
        let styledSvelte = try tokens(svelte, language: .svelte)
        try need(styledSvelte.contains { $0.0 == "interface" && $0.1 == .keyword }
            && styledSvelte.contains { $0.0 == "button" && $0.1 == .keyword }
            && styledSvelte.contains { $0.0 == "color" && $0.1 == .property }, "svelte-script-and-style")

        let outlines: [(TextSyntaxLanguage, String, [String])] = [
            (.astro, astro, ["Frontmatter", "Template"]),
            (.vue, vue, ["Script Setup", "Script", "Template", "Script"]),
            (.svelte, svelte, ["Script", "Markup", "Styles"]),
        ]
        for (language, draft, titles) in outlines {
            let outline = EditorDocumentOutline.prepare(text: draft, syntax: TextSyntax.color(draft, language: language),
                language: language, lines: .init(draft), cancelled: { false })
            try need(outline.availability == .ready && outline.entries.map(\.title) == titles
                && outline.scopes.allSatisfy { $0.entry.offset < $0.end && $0.tags == nil },
                "component-outline-sections-" + language.rawValue)
        }
        let unfinished = "<script lang=\"ts\">const a = 1"
        let draftOutline = EditorDocumentOutline.prepare(text: unfinished, syntax: TextSyntax.color(unfinished, language: .svelte),
            language: .svelte, lines: .init(unfinished), cancelled: { false })
        try need(draftOutline.availability == .limited && draftOutline.entries.map(\.title) == ["Script"]
            && draftOutline.scopes.isEmpty, "component-outline-incomplete-block")

        for (name, language) in [("astro", TextSyntaxLanguage.astro), ("vue", .vue), ("svelte", .svelte)] {
            try need(EditorOpeningSupport.key(forFilename: "Component." + name) == name
                && TextSyntaxLanguage.inferred(extension: name) == language
                && EditorDocumentPreview.Format(language) == nil, "component-source-only-admission-" + name)
        }
        guard case .plain(.cancelled) = TextSyntax.color(astro, language: .astro, cancelled: { true }) else {
            throw Failure(stage: "component-syntax-cancellation")
        }
    }

    private static func verifyZigSyntaxModel() throws {
        let zig = #"""
            const std = @import("std");
            const Counter = struct {
                pub fn @"next value"(amount: u32) u32 {
                    return amount + 0x1f;
                }
            };
            extern "c" fn installed() void;
            const snippet =
                \\ fake fn unused() { "🧭"
            ;
            // fn ignored() {}
            test "café 🧭" { const ratio = 0x1.fp+3; }
            """#
        let syntax = TextSyntax.color(zig, language: .zig)
        guard case .tokens(let styled) = syntax else { throw Failure(stage: "zig-source-tokens") }
        let source = zig as NSString
        func has(_ text: String, kind: TextSyntaxToken.Kind) -> Bool {
            styled.contains { $0.kind == kind && source.substring(with: $0.range) == text }
        }
        try need(has("@import", kind: .function) && has(#"@"next value""#, kind: .string)
            && has("u32", kind: .type) && has("0x1.fp+3", kind: .number)
            && styled.filter { $0.kind == .comment }.count == 1, "zig-functions-types-literals")
        let opaque = TextSyntax.contextTokens(zig, language: .zig)
        guard case .tokens(let context) = opaque,
              context.contains(where: { $0.kind == .string && source.substring(with: $0.range).hasPrefix(#"\\"#) }) else {
            throw Failure(stage: "zig-multiline-string-stays-opaque")
        }
        let delimiters = EditorDelimiterWalk.capture(in: zig, syntax: syntax, cancelled: { false })
        let outline = EditorDocumentOutline.prepare(text: zig, syntax: syntax, language: .zig, lines: .init(zig),
            preparedDelimiters: delimiters, cancelled: { false })
        try need(outline.availability == .ready && outline.entries.map(\.title) == ["Counter", #"@"next value""#, "installed", "café 🧭"]
            && outline.entries.map(\.depth) == [0, 1, 0, 0] && outline.scopes.count == 3,
            "zig-checked-outline-and-scope")
        let zon = #".{ .name = .demo, .version = "0.1.0", .hash = 0b10_01, .active = true }"#
        let manifest = zon as NSString
        guard case .tokens(let keys) = TextSyntax.color(zon, language: .zon) else { throw Failure(stage: "zon-tokens") }
        try need(keys.filter { $0.kind == .property }.map { manifest.substring(with: $0.range) } == ["name", "version", "hash", "active"]
            && keys.contains { $0.kind == .number && manifest.substring(with: $0.range) == "0b10_01" },
            "zon-fields-and-numeric-literal")
        try need(EditorOpeningSupport.syntax(forFilename: "main.zig") == .zig
            && EditorOpeningSupport.syntax(forFilename: "build.zig.zon") == .zon
            && EditorDocumentPreview.Format(.zig) == nil && EditorDocumentPreview.Format(.zon) == nil,
            "zig-source-only-admission")

        let declaration = "fn pack(comptime Tag: type, noalias bytes: []const u8, count: usize) void {}\n"
        let typed = try lookupCallParameters(declaration + "test \"sample\" { pack(Tag, ¦); }", language: .zig)
        try need(typed?.argument == 2 && typed?.candidates.first?.parameter == "noalias bytes: []const u8",
            "Zig call help points to the current named operand")
        func arguments(_ body: String, using source: String? = nil) throws -> String? {
            try lookupCallParameters((source ?? declaration) + body, language: .zig, includesArgumentTemplates: true)?
                .candidates.first?.argumentTemplate?.text
        }
        try need(try arguments("fn run() void { pack(¦); }") == "<#Tag#>, <#bytes#>, <#count#>",
            "Zig inserts the named parameters from a checked file-level function")
        for body in ["fn run() void { const pack = alias; pack(¦); }", "fn run() void { library.pack(¦); }",
                     "fn run() void { library. // selector\npack(¦); }", "fn run() void { pack(Tag, ¦); }",
                     "const Report = struct { fn run() void { pack(¦); } };",
                     "fn pack(x: usize) void {}\nfn run() void { pack(¦); }"] {
            try need(try arguments(body) == nil, "Zig leaves qualified, nested, shadowed or ambiguous calls unchanged")
        }
        try need(try arguments("fn run() void { pack(¦); }", using: "extern fn pack(_: usize) void;\n") == nil,
            "Zig leaves bodyless declarations unchanged")

        let member = "pub fn pack(bytes: []const u8, count: usize) void {}"
        let namespace = "const Codec = struct { \(member) };\n"
        let qualified = try lookupCallParameters(declaration + namespace + "test \"run\" { Codec.pack(bytes, ¦); }", language: .zig)
        try need(qualified?.candidates.first?.signature.hasPrefix("Codec.pack(") == true
            && qualified?.candidates.first?.parameter == "count: usize", "Zig identifies the local namespace method and active argument")
        try need(try arguments("fn run() void { Codec.pack(¦); }", using: declaration + namespace) == "<#bytes#>, <#count#>",
            "The qualified Zig template uses the checked namespace even with a same-named file-level declaration")
        for variant in [
            (namespace, "fn run(Codec: type) void { Codec.pack(¦); }"),
            (namespace, "test \"sample\" { const Codec = alias; Codec.pack(¦); }"),
            (namespace, "fn run() void { Outer.Codec.pack(¦); }"),
            ("const Codec = @import(\"codec.zig\");\n", "fn run() void { Codec.pack(¦); }"),
            ("const Codec = struct { \(member) }.Nested;\n", "fn run() void { Codec.pack(¦); }"),
            ("comptime { \(namespace) }\n", "fn run() void { Codec.pack(¦); }"),
            ("const Codec = struct { const Sub = struct { \(member) }; };\n", "fn run() void { Codec.pack(¦); }"),
        ] {
            try need(try arguments(variant.1, using: variant.0) == nil, "Zig refuses an imported, rebound or uncertain namespace")
        }
    }

    private static func verifyHCLReferenceModel() throws {
        let draft = #"""
            variable "region" {
              default = "generated"
            }
            variable "shadowed" {
              default = 1
            }
            locals {
              threshold = 2
              detail = { threshold = 3, only_nested = true }
              scope = [for item, var in [] : var.shadowed]
            }
            module "compute" {
              source = "./generated"
            }
            output "example" {
              value = [ var.region, local.threshold, module.compute.result ]
              literal = "var.region"
              wrapped = {
                value = object.
                  local.threshold
              }
              # local.threshold
              bad = local.only_nested
            }
            """#.replacingOccurrences(of: "\n", with: "\r\n")
        let source = draft as NSString
        func match(_ selected: String, target: String, identifier: String) throws {
            let caret = source.range(of: selected).location + 3
            let result = EditorHCLSyntax.declaration(in: draft, at: caret, cancelled: { false })
            guard case .matches(let name, let rows, let more) = result else { throw Failure(stage: "HCL reference \(identifier)") }
            try need(name == identifier && rows.map(\.offset) == [source.range(of: target).location] && !more,
                "HCL reference retains exact native source offset")
        }
        try match("var.region", target: "variable \"region\"", identifier: "var.region")
        try match("local.threshold", target: "threshold = 2", identifier: "local.threshold")
        try match("module.compute.result", target: "module \"compute\"", identifier: "module.compute")
        for rejected in ["var.shadowed", "\"var.region\"", "  local.threshold\r\n", "# local.threshold", "local.only_nested"] {
            let range = source.range(of: rejected)
            let offset = range.location + (rejected.hasPrefix("# ") || rejected.hasPrefix("  ") ? 4 : 2)
            guard case .unavailable = EditorHCLSyntax.declaration(in: draft, at: offset, cancelled: { false }) else {
                throw Failure(stage: "HCL ignored lexical reference")
            }
        }
        let duplicate = "variable \"region\" {}\nvariable \"region\" {}\noutput \"out\" { value = var.region }"
        let duplicateCaret = (duplicate as NSString).range(of: "var.region").location + 4
        let escaped = duplicate.replacingOccurrences(of: "region\" {}\noutput", with: #"reg\u0069on" {}"# + "\noutput")
        let escapedCaret = (escaped as NSString).range(of: "var.region").location + 4
        guard case .unavailable = EditorHCLSyntax.declaration(in: duplicate, at: duplicateCaret, cancelled: { false }),
              case .unavailable = EditorHCLSyntax.declaration(in: escaped, at: escapedCaret, cancelled: { false }),
              case .unavailable = EditorHCLSyntax.declaration(in: draft, at: source.range(of: "var.region").location,
                cancelled: { true }) else { throw Failure(stage: "HCL ambiguous or cancelled reference") }
    }

    private static func verifyDocumentStatisticsModel() throws {
        let format = TextDocumentFormat(bom: true, lineEnding: .crlf)
        let text = "one β\ncafe\u{301} lab\n"
        let source = text as NSString
        let ranges = ["β", "cafe\u{301}", "one"].map { source.range(of: $0) }
        let stats = try EditorTextStatistics.measure(text, format: format, selected: ranges)
        try need(stats.document == .init(lines: 3, words: 4, characters: 15, bytes: 23)
            && stats.selection == .init(lines: 2, words: 3, characters: 8, bytes: 11) && stats.unicodeSelection == nil,
            "document-statistics-count-composed-text-and-selected-lines-once")
        let newline = source.range(of: "\n")
        let selectedNewline = try EditorTextStatistics.measure(text, format: format, selected: [newline])
        try need(selectedNewline.selection == .init(lines: 1, words: 0, characters: 1, bytes: 2),
            "document-statistics-selection-uses-save-line-endings-without-bom")
        let literal = try EditorTextStatistics.measure("A\u{FEFF}B\n", format: .init(bom: false, lineEnding: .lf),
            selected: [r(1, 2)])
        try need(literal.selection?.characters == 2 && literal.selection?.bytes == 4,
            "document-statistics-selection-keeps-literal-leading-u-feff")
        let invisible = try EditorTextStatistics.measure("A\u{FEFF}B\n",
            format: .init(bom: false, lineEnding: .lf), selected: [r(1, 1)])
        try need(invisible.unicodeSelection?.displayValue == "U+FEFF", "document-statistics-identifies-an-invisible-scalar")
        let decomposed = try EditorTextStatistics.measure("e\u{301}", format: format, selected: [r(0, 2)])
        try need(decomposed.selection?.characters == 1
            && decomposed.unicodeSelection == .init(codePoints: [0x0065, 0x0301], hasMore: false),
            "document-statistics-identifies-original-scalar-order")
        let combined = "a" + String(repeating: "\u{301}", count: 16)
        let bounded = try EditorTextStatistics.measure(combined, format: format, selected: [r(0, 17)])
        try need(bounded.unicodeSelection?.codePoints.count == 8 && bounded.unicodeSelection?.hasMore == true,
            "document-statistics-bounds-a-single-long-grapheme")
        let utf16Format = TextDocumentFormat(bom: true, lineEnding: .crlf, encoding: .utf16BigEndian)
        let utf16Text = "A🧭\nB"
        let emoji = (utf16Text as NSString).range(of: "🧭")
        let utf16Stats = try EditorTextStatistics.measure(utf16Text, format: utf16Format, selected: [emoji])
        let utf16Bytes = Data([0xfe, 0xff, 0, 0x41, 0xd8, 0x3e, 0xdd, 0xed, 0, 13, 0, 10, 0, 0x42])
        let decoded = try TextDocumentValue.originalLocal(utf16Bytes)
        try need(utf16Stats.document.bytes == 14 && utf16Stats.selection?.bytes == 4
            && decoded.text == utf16Text && decoded.format == utf16Format,
            "document-statistics-and-native-draft-use-the-saved-UTF16-profile")
        let empty = try EditorTextStatistics.measure("", format: .init(bom: false, lineEnding: .lf),
            selected: [.init(location: 0, length: 0)])
        try need(empty.document == .init(lines: 1, words: 0, characters: 0, bytes: 0) && empty.selection == nil,
            "document-statistics-empty-draft-and-caret")
        do {
            _ = try EditorTextStatistics.measure(text, format: format,
                selected: [.init(location: 0, length: 3), .init(location: 1, length: 3)])
            throw Failure(stage: "document-statistics-overlapping-selection")
        } catch TextDocumentFailure.staleEdit {}
    }

    private static func verifyTOMLKeyPathModel() throws {
        let sample = #"""
            name = "demo"

            [workspace . 'cargo.features']
            "build.id" . enabled = true # checked comment
            tags = [
                "a.push",
                "b.push",
            ]

            [["crate\u0073"]]
            title = "first"

            ["crates".metadata]
            marker = "paired"
            """#
        let source = sample as NSString
        func lookup(_ text: String) throws -> EditorTOMLOutline.KeyPathLookup {
            try EditorTOMLOutline.keyPath(in: sample, selection: source.range(of: text))
        }
        try need(try lookup("demo") == .found("name") && lookup("true") == .found(#"workspace.'cargo.features'."build.id".enabled"#),
            "toml-root-and-quoted-dotted-keys")
        try need(try lookup("cargo.features") == .found("workspace.'cargo.features'")
            && lookup("a.push") == .found("workspace.'cargo.features'.tags"), "toml-table-header-and-multiline-value")
        try need(try lookup("checked comment") == .noKey && lookup("paired") == .arrayTable && lookup("first") == .arrayTable,
            "toml-comments-and-array-table-prefix")
        let path = #"workspace . "cargo.features" . 'build.id' . enabled"#
        let target = source.range(of: #""build.id""#).location
        try need(try EditorTOMLOutline.location(of: path, in: sample) == .found(target)
            && EditorTOMLOutline.location(of: "workspace.'cargo.features'", in: sample) == .found(source.range(of: "[workspace").location),
            "toml-jump-matches-quoted-components-and-explicit-table")
        try need(try EditorTOMLOutline.location(of: "crates.metadata.marker", in: sample) == .arrayTable
            && EditorTOMLOutline.location(of: "workspace.unknown", in: sample) == .missing
            && EditorTOMLOutline.location(of: "workspace..tags", in: sample) == .invalidPath
            && EditorTOMLOutline.location(of: "name = extra", in: sample) == .invalidPath,
            "toml-jump-refuses-inexact-and-ambiguous-targets")
        let aliases = #"""
            "setting" = "one"
            setting = "two"
            """#
        let duplicate = (aliases as NSString).range(of: "one")
        try need(try EditorTOMLOutline.keyPath(in: aliases, selection: duplicate) == .ambiguous
            && EditorTOMLOutline.location(of: "'setting'", in: aliases) == .ambiguous, "toml-duplicate-key-identity")
        let broken = "[invalid.]\nsetting = true"
        let brokenValue = (broken as NSString).range(of: "true")
        try need(try EditorTOMLOutline.keyPath(in: broken, selection: brokenValue) == .unavailable, "toml-incomplete-parent-refusal")
        let table = String(repeating: "a", count: 600), key = String(repeating: "b", count: 600)
        let long = "[\(table)]\n\(key) = true\n"
        try need(try EditorTOMLOutline.location(of: table + "." + key, in: long) == .found(table.count + 3),
            "toml-combined-path-round-trip-beyond-one-statement-limit")
        let inline = #"""
            [service]
            runtime = {
                settings = { "log.level" = "x, } # ignored", mode.fast = true },
                # fake = "comment",
                replicas = [{ id = "first" }, { id = "second" }],
                quoted = 'end',
            }
            defaults = {}
            """#.replacingOccurrences(of: "\n", with: "\r\n")
        let inlineSource = inline as NSString
        let log = inlineSource.range(of: "x, } # ignored")
        let fullPath = #"service.runtime.settings."log.level""#
        try need(try EditorTOMLOutline.keyPath(in: inline, selection: log) == .found(fullPath)
            && EditorTOMLOutline.location(of: fullPath, in: inline) == .found(inlineSource.range(of: #""log.level""#).location)
            && EditorTOMLOutline.location(of: "service.runtime.settings.mode.fast", in: inline) == .found(inlineSource.range(of: "mode.fast").location)
            && EditorTOMLOutline.location(of: "service.defaults", in: inline) == .found(inlineSource.range(of: "defaults").location),
            "toml-inline-table-multiline-nested-and-quoted-paths")
        try need(try EditorTOMLOutline.location(of: "service.runtime.fake", in: inline) == .missing
            && EditorTOMLOutline.location(of: "service.runtime.replicas.id", in: inline) == .missing
            && EditorTOMLOutline.keyPath(in: inline, selection: inlineSource.range(of: "second")) == .found("service.runtime.replicas"),
            "toml-inline-strings-comments-and-array-contents-stay-opaque")
        let conflict = "settings = { level = 1 }\n[settings.network]\nport = 80\n"
        let duplicateInline = "settings = { level = 1, 'level' = 2 }"
        try need(try EditorTOMLOutline.location(of: "settings.level", in: conflict) == .ambiguous
            && EditorTOMLOutline.location(of: "settings.network.port", in: conflict) == .ambiguous
            && EditorTOMLOutline.location(of: "settings.level", in: duplicateInline) == .ambiguous,
            "toml-inline-path-conflicts-stay-unresolved")
        for malformed in ["settings = { a = 1 b = 2 }", "settings = { a = \"x\" b = 2 }", "settings = { a = , }"] {
            try need(try EditorTOMLOutline.location(of: "settings.a", in: malformed) == .unavailable,
                "toml-inline-malformed-value-or-key-separator")
        }
        let renameSource = #"""
            title = '🧭'
            [server]
            "service.name" = 'default' # keep this comment
            fallback.port = 88
            options = { state = "ok", enabled = true }
            [[replicas]]
            member = true
            """#.replacingOccurrences(of: "\n", with: "\r\n")
        let authored = renameSource as NSString
        func renamePlan(_ key: String) throws -> EditorTOMLOutline.KeyRename? {
            try EditorTOMLOutline.renameTarget(in: renameSource, selection: authored.range(of: key))
        }
        guard let rename = try renamePlan(#""service.name""#), let edit = rename.replacement(for: " 'service 🧭' "),
              let nested = try renamePlan("state"), let nestedEdit = nested.replacement(for: "running")
        else { throw Failure(stage: "TOML rename plan") }
        let edited = authored.replacingCharacters(in: edit.range, with: edit.text)
        try need(edit.range == authored.range(of: #""service.name""#) && edit.selection.length == "'service 🧭'".utf16.count
            && edited.contains("'service 🧭' = 'default' # keep this comment\r\n")
            && nestedEdit.range == authored.range(of: "state")
            && authored.replacingCharacters(in: nestedEdit.range, with: nestedEdit.text).contains(#"options = { running = "ok", enabled = true }"#),
            "toml-rename-leaf-with-exact-utf16-and-unchanged-neighbors")
        try need(try EditorTOMLOutline.location(of: "server.'service 🧭'", in: edited) == .found(edit.range.location)
            && rename.replacement(for: "fallback") == nil && rename.replacement(for: "'service.name'") == nil
            && rename.replacement(for: "split.name") == nil && rename.replacement(for: "with = value") == nil
            && nested.replacement(for: #""enabl\u0065d""#) == nil, "toml-rename-rejects-existing-and-implicit-name-collisions")
        try need(try renamePlan("member") == nil && renamePlan("replicas") == nil && renamePlan("fallback") == nil
            && renamePlan("this comment") == nil && renamePlan("'default'") == nil && renamePlan("options") == nil,
            "toml-rename-holds-table-scopes-array-tables-values-and-comments")
        let duplicateTable = "[server]\nport = 123\n[server]\nname = 'web'\n"
        try need(try EditorTOMLOutline.renameTarget(in: duplicateTable, selection: (duplicateTable as NSString).range(of: "port")) == nil,
            "toml-rename-refuses-an-ambiguous-enclosing-table")
    }

    private static func verifyNixSyntaxModel() throws {
        let text = #"""
            { pkgs, ... }:
            rec {
              # fake = "";
              imports = [ ./configuration.nix <nixpkgs> ];
              system.stateVersion = "26.05";
              script = ''
                echo ''${shell_var}
                echo ${if true then "nested ${ { concealed = 1; }.concealed }" else "other"}
                fakeKey = false;
              '';
              options = { nested = 1.25e+2; another = true; };
              dynamic = { ${computed} = null; };
              compare = a == b;
              quoted = "before \"x\" ${pkgs.name} after";
            }
            """#
        let source = text as NSString
        let syntax = TextSyntax.color(text, language: .nix)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "nix-token-model") }
        let names = tokens.filter { $0.kind == .property }.map { source.substring(with: $0.range) }
        try need(names == ["imports", "stateVersion", "script", "options", "nested", "another", "dynamic", "compare", "quoted"],
            "nix-inert-interpolation-and-dotted-assignments")
        let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
        try need(strings.contains("./configuration.nix") && strings.contains("<nixpkgs>")
            && strings.contains(where: { $0.hasPrefix("''") && $0.contains("fakeKey") && $0.hasSuffix("''") })
            && tokens.contains { $0.kind == .number && source.substring(with: $0.range) == "1.25e+2" },
            "nix-literal-syntax")
        let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .nix, lines: .init(text), cancelled: { false })
        try need(outline.availability == .ready && outline.entries.map(\.title).contains("system.stateVersion")
            && outline.entries.first(where: { $0.title == "nested" })?.depth == 1,
            "nix-attribute-outline")
        try need(EditorOpeningSupport.syntax(forFilename: "flake.nix") == .nix
            && EditorOpeningSupport.syntax(forFilename: "default.nix") == .nix && EditorDocumentPreview.Format(.nix) == nil,
            "nix-source-opening")
    }

    private static func verifyClojureSyntaxModel() throws {
        let draft = #"""
            (ns example.core)
            ; (defn line-comment [] nil)
            #_#_ (def skipped-one "}") (def skipped-two "[")
            '(defn quoted [] true)
            #?(:clj (def platform "jvm") :cljs (def platform "js"))
            (defn ^:private render! [x]
              (let [bracket \] literal #"[\]{}]"]
                (str (if x "🧭" nil) bracket literal)))
            (defrecord Result [name])
            """#
        let syntax = TextSyntax.color(draft, language: .clojure)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "Clojure token model") }
        let text = draft as NSString
        func samples(_ kind: TextSyntaxToken.Kind) -> [String] {
            tokens.filter { $0.kind == kind }.map { text.substring(with: $0.range) }
        }
        try need(samples(.comment).count == 2 && samples(.comment).last?.contains("skipped-two") == true
            && samples(.string).contains(#"\]"#) && samples(.string).contains(#"#"[\]{}]""#)
            && samples(.property).contains(":private"), "Opaque Clojure comments and reader literals")
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .clojure, lines: .init(draft), cancelled: { false })
        try need(outline.availability == .ready && outline.entries.map(\.title) == ["example.core", "render!", "Result"]
            && outline.entries.map(\.kind) == [.heading, .function, .type] && outline.scopes.count == 3,
            "Navigate literal Clojure declarations")
        let closing = text.range(of: "[x]").location + 2
        try need(EditorBracketNavigation.matching.plan(text: draft, selection: r(closing - 2), language: .clojure) == .select(r(closing)),
            "Match code brackets around retained reader literals")

        let data = #"""
            {:edn/instant #inst "2025-01-01"
             :literal \;
             #_ :hidden #_ {:not-a-key 1}
             "label" #app/tag {:nested 1}
             :numbers [1, -2.5M, nil]}
            """#
        let ednSyntax = TextSyntax.color(data, language: .edn)
        let values = EditorDocumentOutline.prepare(text: data, syntax: ednSyntax, language: .edn, lines: .init(data), cancelled: { false })
        try need(values.availability == .ready && values.entries.map(\.title) == [":edn/instant", ":literal", #""label""#, ":numbers"],
            "EDN top-level map keys preserve reader form boundaries")
        let unfinished = "{:ready 1 :partial"
        let partial = EditorDocumentOutline.prepare(text: unfinished, syntax: TextSyntax.color(unfinished, language: .edn),
            language: .edn, lines: .init(unfinished), cancelled: { false })
        try need(partial.availability == .limited && partial.entries.map(\.title) == [":ready"], "EDN partial outline")
        let deep = String(repeating: "[", count: 70) + String(repeating: "]", count: 70)
        try need(TextSyntax.color(deep, language: .edn) == .plain(.tokenBudget)
            && TextSyntax.color(draft, language: .clojure, cancelled: { true }) == .plain(.cancelled), "Reader limits")
        for name in ["main.clj", "main.cljs", "main.cljc"] {
            try need(EditorOpeningSupport.syntax(forFilename: name) == .clojure, "Clojure source opening")
        }
        try need(EditorOpeningSupport.syntax(forFilename: "deps.edn") == .edn
            && TextSyntaxLanguage.edn.lineCommentStyle?.prefix == ";", "EDN source and comment support")
    }

    private static func verifyStarlarkModel() throws {
        let draft = #"""
            # cc_library(name = "outside the draft structure")
            load(":tool.bzl", name = "loaded_symbol")
            native.cc_library(
                deps = [select({"//conditions:default": [":source"]}), helper(name = "nested")],
                name = "library",
            )
            cc_test(name = 'smoke') # local test
            def encode(value):
                """def hidden(): cc_library(name = "inside a string")"""
                return str(value) if value != None else "🧭"
            assigned = cc_library(name = "assignment")
            cc_library(name = computed_name(), name = "duplicate")
            cc_library(name = "prefix" + variant)
            still_assigned = \
            cc_library(name = "continuation")
            """#
        let syntax = TextSyntax.color(draft, language: .starlark)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "Starlark lexical model") }
        let source = draft as NSString
        func spellings(_ kind: TextSyntaxToken.Kind) -> [String] {
            tokens.filter { $0.kind == kind }.map { source.substring(with: $0.range) }
        }
        try need(spellings(.keyword).contains("load") && spellings(.keyword).filter({ $0 == "def" }).count == 1
            && spellings(.comment).count == 2 && spellings(.literal).contains("None")
            && spellings(.string).contains("'smoke'"), "Starlark keywords, comments and string boundaries")
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .starlark,
            lines: .init(draft), cancelled: { false })
        try need(outline.availability == .ready && outline.entries.map(\.title) == ["library", "smoke", "encode"]
            && outline.entries.map(\.kind) == [.element, .element, .function] && outline.scopes.count == 3,
            "Only directly named calls and functions in the captured Starlark source")
        let pair = source.range(of: "cc_test(")
        try need(EditorBracketNavigation.matching.plan(text: draft, selection: r(NSMaxRange(pair) - 1), language: .starlark)
            == .select(r(source.range(of: "') # local test").location + 1)), "Match Starlark code delimiters")
        let partial = draft + "\nvalues = [\ncc_library(name = \"unfinished\")\n"
        let partialOutline = EditorDocumentOutline.prepare(text: partial, syntax: TextSyntax.color(partial, language: .starlark),
            language: .starlark, lines: .init(partial), cancelled: { false })
        try need(partialOutline.availability == .limited && partialOutline.entries.map(\.title) == outline.entries.map(\.title),
            "An incomplete enclosing value does not mint a top-level build target")
        for name in ["BUILD", "BUILD.bazel", "MODULE.bazel", "REPO.bazel", "WORKSPACE", "tool.bzl", "tool.star"] {
            try need(EditorOpeningSupport.syntax(forFilename: name) == .starlark
                && EditorOpeningSupport.inlineSourceLanguage(forFilename: name) == .starlark, "Bazel and Starlark file opening")
        }
        try need(TextSyntaxLanguage.starlark.lineCommentStyle?.prefix == "#" && EditorIndentation.supportsCodeStructure(.starlark),
            "Language-specific line comments and indentation")
    }

    private static func verifyBazelTargetNavigation() throws {
        let draft = #"""
            # A :library label in a comment.
            cc_library(name = "library", srcs = ["source.cc"])
            cc_test(name = "smoke", deps = [":library"])
            """#
        func target(_ text: String, at spelling: String) -> EditorDraftReferenceResult {
            let selected = (text as NSString).range(of: spelling)
            guard selected.location != NSNotFound else { return .unavailable("Missing generated selection") }
            return EditorStarlarkOutline.findLocalTarget(in: text, at: selected.location + 2, cancelled: { false })
        }
        guard case .matches("library", let results, false) = target(draft, at: #"":library""#) else {
            throw Failure(stage: "Find a matching literal Bazel target")
        }
        try need(results.count == 1 && results.first?.line == 2
            && results.first?.offset == (draft as NSString).range(of: "cc_library").location, "Jump to the declaration in the same draft")
        let unsupported = [
            (draft, "A :library"),
            (draft + "\n" + #"cc_library(name = "library")"#, #"":library""#),
            (draft + "\ninterrupted = [", #"":library""#),
            (draft + "\n" + #"x = "//package:library""#, #""//package:library""#),
            (draft + "\nx = r':library'", "':library'"),
            (draft + "\nx = [':library'\n    + suffix]", "':library'"),
            (draft + "\nx = [':../library']", "':../library'")
        ]
        for (text, label) in unsupported {
            guard case .unavailable = target(text, at: label) else { throw Failure(stage: "Exclude nonlocal or ambiguous Bazel names") }
        }
        try need(EditorStarlarkOutline.isBazelBuildFile("BUILD") && EditorStarlarkOutline.isBazelBuildFile("BUILD.bazel")
            && !EditorStarlarkOutline.isBazelBuildFile("WORKSPACE") && !EditorStarlarkOutline.isBazelBuildFile("helpers.bzl"),
            "Label navigation is limited to Bazel package build files")
    }

    private static func verifyEditorConfigModel() throws {
        let draft = """
            # Configuration for the generated project
            root = TRUE
            [Sources/file[ab].{swift,txt}]
            indent_size = unset
            custom_key = retain # and ; exactly
            ; A genuine full-line comment
            [*.txt]
            indent_size = 2
            root = false
            """
        let source = draft as NSString
        let syntax = TextSyntax.color(draft, language: .editorConfig)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "editorconfig-token-model") }
        let comments = tokens.filter { $0.kind == .comment }.map { source.substring(with: $0.range) }
        let values = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
        try need(comments.count == 2 && values.contains("retain # and ; exactly")
            && tokens.contains { $0.kind == .literal && source.substring(with: $0.range) == "unset" },
            "editorconfig-literal-values-and-comments")
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .editorConfig,
            lines: .init(draft), cancelled: { false })
        let patterns = outline.entries.filter { $0.kind == .heading }
        try need(patterns.map(\.title) == ["Sources/file[ab].{swift,txt}", "*.txt"]
            && outline.scopes.count == 2 && outline.diagnostic?.line == 9, "editorconfig-patterns-and-root-placement")
        guard case .document(let blocks)? = EditorDocumentPreview.prepare(draft, format: .editorConfig, outline: outline,
            syntax: syntax, cancelled: { false }) else { throw Failure(stage: "editorconfig-structure") }
        try need(blocks.contains { $0.spans.contains { $0.text.contains("unset · Clears the inherited value") } }
            && blocks.contains { $0.sourceLine == 9 && $0.spans.contains { $0.text.contains("above the first section") } },
            "editorconfig-structure-and-diagnostic-navigation")
        let invalid = "[*]\nindent_size: 2"
        let legacy = TextSyntax.color(invalid, language: .ini)
        let strict = TextSyntax.color(invalid, language: .editorConfig)
        let invalidOutline = EditorDocumentOutline.prepare(text: invalid, syntax: strict, language: .editorConfig,
            lines: .init(invalid), cancelled: { false })
        try need(legacy != strict && invalidOutline.diagnostic?.line == 2
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: ".editorconfig") == .editorConfig,
            "editorconfig-distinct-separator-and-source-opening")
    }

    private static func verifyPerlSyntaxModel() throws {
        let draft = #"""
        #!/usr/bin/env perl
        package Example::Text v1.2.3;
        my ($first, $second) = (<<'FIRST', <<~"SECOND");
        sub FirstHeredoc { broken [ }
        FIRST
            package SecondHeredoc {
            SECOND
        my $words = qw{first sub Quoted};
        my $replacement = 'café';
        $replacement =~ s{caf.}{sub Replacement \{ };
        my $text = $first // 'fallback';

        =head1 Example
        sub InPOD { broken ]
        =cut
        format STDOUT =
        sub InFormat {
        .
        class Document :isa(Base::Document) {
            method title ($prefix = "🧭") {
                my ($group, $version) = ($(, $]);
                return $prefix . $text;
            }
        }
        sub load {
            return m/sub Hidden \\{ /;
        }
        __DATA__
        sub FollowingData {
        """#
        let source = draft as NSString, syntax = TextSyntax.color(draft, language: .perl)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "Perl lexical model") }
        let lines = EditorLineIndex(draft)
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .perl, lines: lines, cancelled: { false })
        try need(outline.availability == .ready && outline.entries.map(\.title) == ["Example::Text", "Document", "title", "load"]
            && outline.entries.map(\.depth) == [0, 0, 1, 0] && outline.scopes.count == 3,
            "Keep named Perl definitions out of quoted text, here-documents, POD, format and data blocks")
        let literals = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }.joined(separator: "\n")
        let comments = tokens.filter { $0.kind == .comment }.map { source.substring(with: $0.range) }.joined(separator: "\n")
        try need(literals.contains("FirstHeredoc") && literals.contains("SecondHeredoc") && literals.contains("sub Replacement")
            && literals.contains("sub Hidden") && comments.contains("InPOD") && comments.contains("InFormat") && comments.contains("FollowingData"),
            "Literal and comment ranges preserve the complete payload")
        let returnOffset = source.range(of: "return $prefix").location
        try need(outline.scope(containing: r(returnOffset))?.entry.title == "title"
            && TextSyntax.color(draft, language: .perl, cancelled: { true }) == .plain(.cancelled),
            "Check nested method scope and cancellation")
        try need(["Preview.pm", "publish.pl", "server.psgi"].allSatisfy { EditorOpeningSupport.syntax(forFilename: $0) == .perl }
            && TextSyntaxLanguage.detected(in: draft) == .perl,
            "Recognize Perl scripts, modules, PSGI and a Perl shebang")
    }

    private static func verifyGDScriptModel() throws {
        let linesOfDraft = [
            "# 🧭 func commented():",
            "@tool",
            "class_name Courier",
            "extends Node",
            "signal delivered(count: int)",
            "const EXAMPLE = r\"\"\"",
            "func hidden():",
            "    return route(5) }",
            "\"\"\"",
            "class Job:",
            "    static func route(",
            "        code: int = 0b10_10",
            "    ) -> StringName:",
            "        return &\"route\"",
            "    func résumé() -> NodePath:",
            "        return ^\"Marker/Node\"",
            "func send() -> void:",
            "    var budget := 0xf0_f0",
            "    Job.route(budget)",
            ""
        ]
        for separator in ["\n", "\r\n"] {
            let draft = linesOfDraft.joined(separator: separator)
            let lines = EditorLineIndex(draft), source = draft as NSString
            let syntax = TextSyntax.color(draft, language: .gdScript)
            guard case .tokens(let tokens) = syntax,
                  let brackets = EditorDelimiterWalk.capture(in: draft, syntax: syntax, language: .gdScript, cancelled: { false })
            else { throw Failure(stage: "Recognize GDScript delimiters outside comments and raw strings") }
            let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .gdScript, lines: lines,
                preparedDelimiters: brackets, cancelled: { false })
            try need(outline.availability == .ready && outline.entries.map(\.title) == ["Courier", "delivered", "Job", "route", "résumé", "send"]
                && outline.entries.map(\.depth) == [0, 0, 0, 1, 1, 0],
                "Find the named script, signal and nested class functions")
            let folds = EditorFoldIndex(brackets.pairs, scopes: outline.scopes, lines: lines, text: draft)
            let function = outline.scopes.first { $0.entry.title == "route" }
            try need(function?.contentStartsAfterLine == 13 && folds.byLine[11] != nil &&
                outline.scopes.map(\.entry.title) == ["Job", "route", "résumé", "send"] &&
                outline.scopes.allSatisfy { $0.pythonDefinition == nil },
                "Fold the entire multiline GDScript signature and its body")
            let literals = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
            let numbers = tokens.filter { $0.kind == .number }.map { source.substring(with: $0.range) }
            let annotation = tokens.first { $0.kind == .keyword && source.substring(with: $0.range) == "@tool" }
            try need(literals.first?.contains("func hidden") == true && literals.dropFirst().elementsEqual(["&\"route\"", "^\"Marker/Node\""])
                && numbers == ["0b10_10", "0xf0_f0"] && annotation != nil,
                "Recognize annotations, raw literals, StringName, NodePath and separated digits")
            let selection = source.range(of: "route", options: .backwards)
            let matches = EditorCodeNameSearch(language: .gdScript, origin: selection, tokens: tokens, lines: lines).find(in: draft, cancelled: { false })
            try need(matches?.matches.map(\.line) == [11, 19], "Find code names without matching literal text")
        }
        try need(EditorOpeningSupport.syntax(forFilename: "Courier.GD") == .gdScript
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Courier.gd") == .gdScript
            && EditorOpeningSupport.recommendedTarget(for: "gd") == .traverse
            && TextSyntaxLanguage.gdScript.lineCommentStyle == .hash
            && TextSyntax.color(linesOfDraft.joined(separator: "\n"), language: .gdScript, cancelled: { true }) == .plain(.cancelled),
            "Use the same authoring classification in Preview and the Editor")
        let snippets = EditorCodeSnippet.available(for: .gdScript)
        guard let template = snippets.first(where: { $0.title == "Static Function" }),
              case .replace(let result) = EditorLineCommands.plan(.insertSnippet(template, .legacy),
                  text: "\t", selection: r(1), maximumBytes: 1024) else { throw Failure(stage: "Fill a GDScript function") }
        try need(result.text == "\tstatic func name() -> void:\n\t\tpass" &&
            (result.text as NSString).substring(with: result.selection) == "name",
            "Insert a static function with current indentation and an editable name")
        let header = "static func route() -> void:"
        guard case .replace(let newline) = EditorIndentation.plan(.newline, text: header, selection: r(header.utf16.count),
            preferences: .legacy, maximumBytes: 1024, language: .gdScript)
        else { throw Failure(stage: "Indent a checked GDScript header") }
        let annotation = "var route:"
        try need(newline.text == "\n\t" && EditorIndentation.plan(.newline, text: annotation, selection: r(annotation.utf16.count),
            preferences: .legacy, maximumBytes: 1024, language: .gdScript) == .native,
            "Indent a function while leaving a type annotation native")
        let properties = [
            ("static var seconds: int:", "\n\t"),
            ("var sample := \"color:\":", "\n\t"),
            ("var seconds: int:\n\tget:", "\n\t\t"),
            ("var seconds: int:\n\tset(updated_value):", "\n\t\t"),
            ("\tvar measurements = sample(\n\t\t10, 12\n\t):", "\n\t\t")
        ]
        for (draft, expected) in properties {
            guard case .replace(let result) = EditorIndentation.plan(.newline, text: draft,
                selection: r(draft.utf16.count), preferences: .legacy, maximumBytes: 1024, language: .gdScript)
            else { throw Failure(stage: "Indent a GDScript property or accessor") }
            try need(result.text == expected, "Use the declared property's or accessor's indentation")
        }
        for draft in ["var seconds: =:", "set(first, second):", "set(value: int):", "get():", "# get:", "\"get:"] {
            try need(EditorIndentation.plan(.newline, text: draft, selection: r(draft.utf16.count),
                preferences: .legacy, maximumBytes: 1024, language: .gdScript) == .native,
                "Leave malformed property and accessor lines to ordinary Return")
        }
        let inlineAccessor = "var seconds: int: get = get_seconds"
        try need(EditorIndentation.plan(.newline, text: inlineAccessor, selection: r("var seconds: int:".utf16.count),
            preferences: .legacy, maximumBytes: 1024, language: .gdScript) == .native,
            "Keep the inline property accessor on its ordinary Return path")
    }

    private static func verifyRubySyntaxModel() throws {
        for (name, key) in [("Library.gemspec", "gemspec"), ("Library.PODSPEC", "podspec"),
                            ("Library.rbi", "rbi"), ("Vagrantfile", "rb")] {
            try need(EditorOpeningSupport.key(forFilename: name) == key
                && EditorOpeningSupport.inlineSourceLanguage(forFilename: name) == .ruby
                && EditorOpeningSupport.recommendedTarget(for: key) == .traverse, "Ruby project source admission")
        }
        try need(EditorOpeningSupport.syntax(forFilename: "Library.podspec.json") == .json,
            "A CocoaPods JSON specification must retain JSON syntax")
        let draft = #"""
            # Ruby source with 🧭 before the declarations
            =begin
            module HiddenComment
            =end
            module Outer::Inner
              TEXT = <<~'SAMPLE'
                def hidden_document
                SAMPLE
              BAG = %W[#{ { key: "quoted ]" }[:key] }
                def hidden_percent
              ]
              MATCH = /x[\/]y/i
              QUOTIENT = 12 / 3
              class Widget < Base
                def self.ready? = true
                def size=(value)
                  @value = value
                end
              end
            end
            __END__
            def hidden_data
            """#
        let source = draft as NSString
        let syntax = TextSyntax.color(draft, language: .ruby)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "ruby-token-model") }
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .ruby,
            lines: .init(draft), cancelled: { false })
        try need(outline.availability == .ready
            && outline.entries.map(\.title) == ["Outer::Inner", "Widget", "self.ready?", "size="]
            && outline.entries.map(\.depth) == [0, 1, 2, 2]
            && outline.entries.last?.line == 16
            && outline.scopes.isEmpty, "ruby-code-outline")
        let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
        try need(strings.contains(where: { $0.contains("hidden_document") })
            && strings.contains(where: { $0.contains("hidden_percent") })
            && strings.contains(#"/x[\/]y/i"#)
            && !strings.contains(where: { $0.contains("/ 3") })
            && tokens.contains { $0.kind == .literal && source.substring(with: $0.range) == "true" },
            "ruby-literal-boundaries")
        try need(EditorOpeningSupport.syntax(forFilename: "Gemfile") == .ruby
            && EditorOpeningSupport.syntax(forFilename: "Rakefile") == .ruby
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Main.RB") == .ruby
            && TextSyntaxLanguage.detected(in: "#!/usr/bin/env ruby\nputs 'hello'") == .ruby
            && EditorDocumentPreview.Format(.ruby) == nil, "ruby-source-opening")
    }

    private static func verifyDartSyntaxModel() throws {
        let draft = #"""
            #!/usr/bin/env dart
            // Emoji 🧭 keeps the offsets against UTF-16
            /* outer /* class Hidden {} */ outer */
            final raw = r'''
            class HiddenRaw {} ${notAnExpression}
            ''';
            final value = "${r'}'} and ${"${map["key"]}"}";
            final numbers = [.5e-2, 0xff_ff, 10_000];
            sealed class Widget { void child() {
                void nested() {}
              }
              int shade(int value) => value;
            }
            mixin class Behavior {}
            extension type WidgetID(int value) {}
            extension on Widget {}
            typedef Renderer<T> = String Function(T value);
            Future<void> run() async {}
            int scale(int value) => value * 2;
            """#
        let source = draft as NSString
        let syntax = TextSyntax.color(draft, language: .dart)
        guard case .tokens(let tokens) = syntax,
              let delimiters = EditorDelimiterWalk.capture(in: draft, syntax: syntax, cancelled: { false })
        else { throw Failure(stage: "dart-token-model") }
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .dart,
            lines: .init(draft), preparedDelimiters: delimiters, cancelled: { false })
        try need(outline.availability == .ready
            && outline.entries.map(\.title) == ["Widget", "child", "shade", "Behavior", "WidgetID", "Renderer", "run", "scale"]
            && outline.entries.map(\.line) == [9, 9, 12, 14, 15, 17, 18, 19]
            && outline.entries.map(\.depth) == [0, 1, 1, 0, 0, 0, 0, 0]
            && outline.scopes.map(\.entry.title) == ["Widget", "child", "Behavior", "WidgetID", "run"],
            "dart-declaration-outline")
        let nested = source.range(of: "nested")
        try need(outline.scrolledScopes(at: nested.location, onLine: 10).map(\.title) == ["Widget", "child"],
            "dart-type-and-method-scope")
        let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
        let numbers = tokens.filter { $0.kind == .number }.map { source.substring(with: $0.range) }
        try need(strings.count == 2 && strings[0].hasPrefix("r'''") && strings[1].hasSuffix(#"map["key"]}"}""#)
            && numbers.prefix(3).elementsEqual([".5e-2", "0xff_ff", "10_000"]),
            "dart-string-and-number-ranges")
        let kotlin = #"val value = """${"{"} suffix""""#
        if case .tokens(let kt) = TextSyntax.color(kotlin, language: .kotlin) {
            let text = kt.filter { $0.kind == .string }.map { (kotlin as NSString).substring(with: $0.range) }
            try need(text.count == 1 && text[0].hasSuffix(#" suffix""""#), "kotlin-interpolation-regression")
        } else { throw Failure(stage: "kotlin-interpolation-regression") }
        try need(EditorOpeningSupport.syntax(forFilename: "Widget.DART") == .dart
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Widget.DART") == .dart
            && EditorOpeningSupport.syntax(forFilename: "lab.auto.tfvars") == .hcl
            && EditorOpeningSupport.syntax(forFilename: "lab.auto.tfvars.json") == .json
            && EditorOpeningSupport.syntax(forFilename: "editor.code-snippets") == .jsonc
            && EditorDocumentPreview.Format(.dart) == nil, "dart-and-configuration-opening")
    }

    private static func verifyLuaCallParameters() throws {
        let declaration = """
        local function format_line(value, width, ...)
          return value, width
        end
        """
        func lookup(_ text: String, inserting: Bool = false) throws -> EditorCallParameterQuery.Result? {
            try lookupCallParameters(text, language: .lua, includesArgumentTemplates: inserting)
        }
        let direct = try lookup(declaration + "\nformat_line(\"READY\", ¦10)")
        try need(direct?.candidates.first?.signature == "format_line(value, width, ...)"
            && direct?.candidates.first?.parameter == "width", "lua-local-positional-signature")
        let vararg = try lookup(declaration + "\nformat_line(\"READY\", 10, 20, ¦30)")
        try need(vararg?.candidates.first?.parameter == "...", "lua-vararg-position")
        let fill = try lookup(declaration + "\nformat_line(\"READY\", 10)\nformat_line(¦)", inserting: true)
        try need(fill?.candidates.first?.argumentTemplate?.text == "<#value#>, <#width#>", "lua-fixed-placeholder-template")
        let withheld = try [
            declaration + "\nobject: -- receiver\nformat_line(¦)",
            declaration + "\nobject.format_line(¦)",
            declaration + "\nformat_line = other\nformat_line(¦)",
            declaration + "\nfunction other(format_line)\n  format_line(¦)\nend",
            declaration + "\nlocal function format_line(other)\n  return other\nend\nformat_line(¦)",
            declaration + "\nformat_line(¦10)",
            "format_line(¦)\n" + declaration,
            declaration.replacingOccurrences(of: "local function", with: "function") + "\nformat_line(¦)"
        ].map { try lookup($0, inserting: true) }
        try need(withheld.allSatisfy { $0 == nil || $0?.candidates.isEmpty == true }, "lua-no-template-for-unchecked-bindings")
    }

    private static func verifyDartAndLuaCodeNames() throws {
        let dart = #"""
            final $value = 1;
            show($value, value, $valueMore); // $value
            final raw = r'$value';
            final text = '${$value}';
            """#
        let dartSource = dart as NSString
        let dartOrigin = dartSource.range(of: "$value")
        guard case .tokens(let dartTokens) = TextSyntax.color(dart, language: .dart),
              let name = EditorCodeNameSearch.identifier(in: dartSource, at: r(dartOrigin.location + 2), language: .dart) else {
            throw Failure(stage: "Dart code name unavailable")
        }
        let dartQuery = EditorCodeNameSearch(language: .dart, origin: name, tokens: dartTokens, lines: .init(dart))
        try need(name == dartOrigin && dartQuery.find(in: dart, cancelled: { false })?.matches.map(\.line) == [1, 2],
            "Dart code name preserves a dollar prefix and skips raw strings and interpolation")

        let lua = """
            local value = 0
            function report:read(value)
                local result = value + 1
                local function child(value)
                    return value
                end
                print([=[value]=], value) -- value
                return result
            end
            print(value)
            """
        func luaSelection(_ draft: String) throws -> (EditorCodeNameSearch, EditorCodeNameSearch.ScopeSelection?) {
            let source = draft as NSString, lines = EditorLineIndex(draft)
            let syntax = TextSyntax.color(draft, language: .lua)
            guard case .tokens(let tokens) = syntax,
                  let origin = EditorCodeNameSearch.identifier(in: source,
                    at: r(source.range(of: "value + 1").location + 2), language: .lua) else {
                throw Failure(stage: "Lua code name unavailable")
            }
            let query = EditorCodeNameSearch(language: .lua, origin: origin, tokens: tokens, lines: lines)
            let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .lua,
                lines: lines, cancelled: { false })
            return (query, outline.scope(containing: origin).flatMap { query.scoped(to: $0, in: outline, source: source) })
        }
        let (query, selection) = try luaSelection(lua)
        guard let selection else { throw Failure(stage: "Lua named method scope unavailable") }
        let scope = query.find(in: lua, within: selection.range, excluding: selection.descendants, cancelled: { false })
        try need(selection.name == "report:read" && scope?.matches.map(\.line) == [2, 3, 7]
            && query.find(in: lua, cancelled: { false })?.matches.map(\.line) == [1, 2, 3, 4, 5, 7, 10],
            "Lua scope skips nested functions, long strings and comments while open-editor search includes the full draft")
        let anonymous = lua.replacingOccurrences(of: "local function child(value)", with: "local child = function(value)")
        try need(try luaSelection(anonymous).1 == nil, "Lua scoped selection withholds unchecked anonymous function boundaries")
    }

    private static func verifyLuaSyntaxModel() throws {
        let draft = #"""
            #!/usr/bin/env lua
            -- 🧭 function line() end
            --[==[ ]=] function block() end ]==]
            local sample = [=[ ]] function str() end { ]=]
            local quoted = "start\z
                  function escaped() end"
            function lib --[[ comment ]].tools:run()
                if true then
                    for i = 1, 2 do
                        local function nested () return 0x1.fp+2 end
                    end
                end
                repeat
                    local function repeatChild() return .5e-2 end
                until true
                return function () return {} end
            end
            global function after() return 0xBADsuffix end
            """#
        let source = draft as NSString
        let syntax = TextSyntax.color(draft, language: .lua)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "lua-token-model") }
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .lua,
            lines: .init(draft), cancelled: { false })
        try need(outline.availability == .ready
            && outline.entries.map(\.title) == ["lib.tools:run", "nested", "repeatChild", "after"]
            && outline.entries.map(\.depth) == [0, 3, 2, 0]
            && outline.entries.map(\.line) == [7, 10, 14, 18], "lua-function-outline")
        try need(outline.scopes.map(\.entry.title) == ["lib.tools:run"]
            && outline.scopes.first?.contentStartsAfterLine == 7
            && outline.scopes.first?.end == source.range(of: "global function").location - 1,
            "lua-fold-ignores-one-line-functions-and-nested-ends")
        func text(_ kind: TextSyntaxToken.Kind) -> [String] {
            tokens.filter { $0.kind == kind }.map { source.substring(with: $0.range) }
        }
        try need(text(.comment).count == 4 && text(.string).count == 2
            && text(.string)[1].contains("function escaped")
            && text(.number) == ["1", "2", "0x1.fp+2", ".5e-2"], "lua-opaque-and-number-ranges")
        let table = "local value = {\"[\",42}"
        let opening = (table as NSString).range(of: "{")
        let closing = (table as NSString).range(of: "}")
        try need(EditorBracketNavigation.matching.plan(text: table, selection: opening, language: .lua)
                == .select(.init(location: NSMaxRange(closing) - 1, length: 0))
            && EditorIndentation.supportsCodeStructure(.lua), "lua-table-navigation")
        try need(EditorOpeningSupport.syntax(forFilename: "Main.LUA") == .lua
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Main.LUA") == .lua
            && TextSyntaxLanguage.detected(in: "#!/usr/bin/env -S lua5.4\nreturn true") == .lua
            && TextSyntaxLanguage.lua.lineCommentStyle == .dash
            && EditorDocumentPreview.Format(.lua) == nil, "lua-source-opening")

        let nested = """
            local function outer(
                name --[[ parameters can wrap ]]
            )
                local function inner()
                    return name
                end
                return inner
            end
            local function unfinished()
                return false
            """
        let lines = EditorLineIndex(nested)
        let structure = EditorDocumentOutline.prepare(text: nested, syntax: TextSyntax.color(nested, language: .lua),
            language: .lua, lines: lines, cancelled: { false })
        let folds = EditorFoldIndex([], scopes: structure.scopes, lines: lines, text: nested)
        let nestedSource = nested as NSString
        try need(structure.entries.map(\.title) == ["outer", "inner", "unfinished"]
            && structure.scopes.map(\.entry.title) == ["outer", "inner"]
            && structure.scope(containing: nestedSource.range(of: "return name"))?.entry.title == "inner"
            && folds.topLevel.map(\.line) == [1]
            && folds.byLine[1].map { nestedSource.substring(with: $0.hidden).contains("return inner")
                && $0.hidden.location == (lines.start(ofLine: 4) ?? 0) - 1 } == true
            && folds.byLine[4].map { nestedSource.substring(with: $0.hidden).contains("return name") } == true
            && folds.byLine[9] == nil, "lua-fold-keeps-multiline-header-and-requires-end")
        let snippets = EditorCodeSnippet.available(for: .lua)
        guard let function = snippets.first(where: { $0.title == "Local Function" }),
              case .replace(let filled) = EditorLineCommands.plan(.insertSnippet(function, .legacy),
                  text: "\t", selection: r(1), maximumBytes: 1024) else { throw Failure(stage: "Fill a Lua function") }
        try need(snippets.map(\.title) == ["If Statement", "For Loop", "Local Function"]
            && filled.text == "\tlocal function name()\n\t\t\n\tend"
            && (filled.text as NSString).substring(with: filled.selection) == "name", "lua-snippet-indentation-and-field")
        if let swift = EditorCodeSnippet.available(for: .swift).first,
           case .replace(let filled) = EditorLineCommands.plan(.insertSnippet(swift, .legacy),
               text: "\t", selection: r(1), maximumBytes: 1024) {
            try need(filled.text == "\tif condition {\n\t\t\n\t}", "swift-snippet-retains-its-closer")
        } else { throw Failure(stage: "Fill a Swift if statement") }
        for (line, indent) in [("if ready then", "    "), ("  while busy do", "      "), ("else", "    "),
                              ("repeat", "    "), ("  local function outer(\n      name\n    )", "      ")] {
            guard case .replace(let newline) = EditorIndentation.plan(.newline, text: line, selection: r(line.utf16.count),
                preferences: .fresh, maximumBytes: 1024, language: .lua) else { throw Failure(stage: "Indent a Lua header") }
            try need(newline.text == "\n" + indent, "Indent the Lua body after the checked header")
        }
        for text in ["-- if ready then", "local label = 'while busy do'", "local value = run()", "function first() print(0)"] {
            try need(EditorIndentation.plan(.newline, text: text, selection: r(text.utf16.count), preferences: .fresh,
                maximumBytes: 1024, language: .lua) == .native, "Leave Lua comments, literals and calls to normal Return")
        }
        let split = "if ready then print(0) end"
        try need(EditorIndentation.plan(.newline, text: split, selection: r("if ready then".utf16.count), preferences: .fresh,
            maximumBytes: 1024, language: .lua) == .native, "Preserve a selection inside a Lua line")
    }

    private static func verifyElixirSyntaxModel() throws {
        let draft = #"""
            #!/usr/bin/env elixir
            # 🧭 defmodule Ignored do
            defmodule Workspace.Tools do
              @doc ~S"""
                  def hidden do
                  end
                  #{not_interpolated}
                """
              def visible(value) do
                label = "value #{%{label: "quoted", nested: ~s|#{%{child: "ok"}}|}}"
                raw = ~RAW|defmodule Hidden #{ "untouched" }|
                rx = ~r/def no_outline/i
                atom = :ready
                named = :"quoted #{:ok}"
                special = ?}
                if true, do: %{label: label}
                0xF_F + 0b10_11 + 0o77 + 1.25e-2
              end
              defp empty?(value), do: value == ""
              defguard is_ready(value) when value == :ready
            end
            defprotocol Workspace.Reader do
              def read(value)
            end
            """#
        let source = draft as NSString
        let syntax = TextSyntax.color(draft, language: .elixir)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "elixir-token-model") }
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .elixir,
            lines: .init(draft), cancelled: { false })
        try need(outline.availability == .ready
            && outline.entries.map(\.title) == ["Workspace.Tools", "visible", "empty?", "is_ready", "Workspace.Reader", "read"]
            && outline.entries.map(\.depth) == [0, 1, 1, 1, 0, 1]
            && outline.entries.first?.offset == source.range(of: "defmodule Workspace.Tools").location, "elixir-outline")
        func parts(_ kind: TextSyntaxToken.Kind) -> [String] {
            tokens.filter { $0.kind == kind }.map { source.substring(with: $0.range) }
        }
        let literals = parts(.string)
        try need(parts(.comment).count == 2 && literals.contains { $0.contains("def hidden") && $0.hasPrefix("~S") }
            && literals.contains { $0.contains("child:") && $0.hasPrefix("\"value") && $0.hasSuffix("}}\"") }
            && literals.contains("?}") && literals.contains("~r/def no_outline/i")
            && parts(.number) == ["0xF_F", "0b10_11", "0o77", "1.25e-2"], "elixir-opaque-source")
        let code = "value = %{literal: ?}, atom: :ok}"
        let codeSource = code as NSString
        let selected = codeSource.range(of: "{")
        let end = codeSource.length - 1
        try need(EditorBracketNavigation.matching.plan(text: code, selection: selected, language: .elixir)
            == .select(.init(location: end, length: 0)), "elixir-bracket-navigation")
        let line = "  defp empty?(value) do"
        let preferences = EditorIndentationPreferences(columns: 2, insertion: .spaces, continuesIndentation: true)
        let newline = EditorIndentation.plan(.newline, text: line, selection: r(line.utf16.count), preferences: preferences,
            maximumBytes: 1024, language: .elixir)
        guard case .replace(let proposed) = newline else { throw Failure(stage: "elixir-block-return") }
        try need(proposed.text == "\n    " && TextSyntaxLanguage.elixir.lineCommentStyle == .hash
            && TextSyntaxLanguage.detected(in: draft) == .elixir
            && EditorOpeningSupport.syntax(forFilename: "mix.exs") == .elixir
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "module.ex") == .elixir
            && EditorDocumentPreview.Format(.elixir) == nil, "elixir-native-support")

        let references = #"""
            defmodule Checklist do
              def approved?(value), do: value != nil
              def check(value), do: !approved?(value) || Other.approved?(value)
              def other(value), do: approved(value)
              def data, do: %{approved?: :approved?, message: "approved?"}
              def raw, do: ~S(approved?)
              def publish!(value), do: value
              def send(value), do: publish!(value)
              # approved?
            end
            """#
        let referenceSource = references as NSString
        let declared = referenceSource.range(of: "approved?")
        let predicate = referenceSource.range(of: "!approved?")
        let atomKey = referenceSource.range(of: "approved?:")
        guard case .tokens(let names) = TextSyntax.color(references, language: .elixir),
              let selected = EditorCodeNameSearch.identifier(in: referenceSource, at: r(predicate.location + 3), language: .elixir,
                tokens: names) else { throw Failure(stage: "elixir-code-name") }
        let search = EditorCodeNameSearch(language: .elixir, origin: selected, tokens: names, lines: .init(references))
        try need(selected == NSRange(location: predicate.location + 1, length: declared.length)
            && search.find(in: references, cancelled: { false })?.matches.map(\.line) == [2, 3, 3]
            && EditorCodeNameSearch.identifier(in: referenceSource, at: r(atomKey.location + 2), language: .elixir, tokens: names) == nil,
            "Elixir code names preserve the suffix and ignore atoms, keyword keys, strings, sigils and comments")
        let bang = referenceSource.range(of: "publish!")
        let bangSearch = EditorCodeNameSearch(language: .elixir, origin: bang, tokens: names, lines: .init(references))
        try need(bangSearch.find(in: references, cancelled: { false })?.matches.map(\.line) == [7, 8],
            "Elixir follows names ending with a bang without trimming their suffix")
    }

    private static func verifyElixirCallParameters() throws {
        func draft(_ expression: String, nested: String = "nil") -> String {
            #"""
            # 🧭 Open draft
            defmodule Workspace.Outer do
              @note ~S/def unexpected(value)/
              defp publish!(source, mode \\ :safe), do: {source, mode}
              def run(input) do
                \#(expression)
              end
              defmodule Inner do
                def publish!(item, limit), do: {item, limit}
                def run do
                  \#(nested)
                end
              end
            end
            defmodule Workspace.Neighbor do
              def publish!(foreign), do: foreign
            end
            """#
        }
        try need(EditorCallParameterQuery.supports(.elixir) && !EditorCallParameterQuery.supportsArgumentTemplates(.elixir),
            "Elixir signature help leaves argument insertion unavailable")
        let marked = draft("publish!(<<1, 2>>, ¦nil)")
        let result = try lookupCallParameters(marked, language: .elixir)
        try need(result?.name == "publish!" && result?.argument == 2 && result?.candidates.count == 1
            && result?.candidates.first?.signature == #"publish!(source, mode \\ :safe)"#
            && result?.candidates.first?.parameter == #"mode \\ :safe"#
            && result?.candidates.first?.entry.offset == (marked as NSString).range(of: "defp publish!").location,
            "Elixir follows the active local parameter after a bitstring and preserves the declaration offset")

        let piped = try lookupCallParameters(draft("input |> publish!(¦nil)"), language: .elixir)
        let anonymous = try lookupCallParameters(draft("publish!(fn left, right -> left + right end, ¦nil)"), language: .elixir)
        try need(piped?.argument == 2 && anonymous?.argument == 2
            && piped?.candidates.first?.parameter == result?.candidates.first?.parameter
            && anonymous?.candidates.first?.parameter == result?.candidates.first?.parameter,
            "Elixir counts the pipe input and keeps nested anonymous parameters in their own argument")
        let nested = try lookupCallParameters(draft("nil", nested: "publish!(1, ¦2)"), language: .elixir)
        try need(nested?.candidates.map(\.signature) == ["publish!(item, limit)"] && nested?.candidates.first?.parameter == "limit",
            "Elixir keeps neighboring and enclosing declarations out of a nested module’s call")

        for expression in ["Neighbor.publish!(¦nil)", "&publish!(¦nil)", "quote do\n publish!(¦nil)\n end",
                           #"~S/publish!(¦nil)/"#, "# publish!(¦nil)"] {
            let refused = try lookupCallParameters(draft(expression), language: .elixir)
            try need(refused == nil, "Elixir holds signature help for a qualified, quoted or opaque call")
        }
        let definition = marked.replacingOccurrences(of: "publish!(<<1, 2>>, ¦nil)", with: "nil")
            .replacingOccurrences(of: "defp publish!(source,", with: "defp publish!(¦source,")
        try need(try lookupCallParameters(definition, language: .elixir) == nil,
            "Elixir does not treat the declaration as a direct call")
        try need(try lookupCallParameters(marked, language: .elixir, cancelled: { true }) == nil,
            "A canceled Elixir query cannot publish a signature")
    }

    private static func verifyCSharpSyntaxModel() throws {
        let draft = #"""
            // ✨ Native text offsets
            #region class Hidden {}
            namespace Workspace.Tools;

            public sealed class Report
            {
                public string Label { get; init; }
                private string Verbatim = @"One ""value"" with }";
                private string Raw = $$"""Outer {{Render("""inner {""")}} {ordinary}""";
                private string Mixed = $@"One {Render("inner }")} ""remaining""";
                private string Text = """
                    record Hidden { }
                    """;
                private int Binary = 0b10_11;
                private long Hex = 0xAB_CL;
                public Report() : base()
                {
                    Send("A closing } stays inside the string");
                }
                public string Format(string value) => value;
                public T Build<T>(T item) => item;
                public void Open()
                {
                    Send('}');
                }
            }

            public record struct Pair(int Count);
            #endregion
            """#
        let source = draft as NSString
        let syntax = TextSyntax.color(draft, language: .csharp)
        guard case .tokens(let tokens) = syntax,
              let pairs = EditorDelimiterWalk.capture(in: draft, syntax: syntax, cancelled: { false })
        else { throw Failure(stage: "csharp-tokens") }
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .csharp,
            lines: .init(draft), preparedDelimiters: pairs, cancelled: { false })
        try need(outline.availability == .ready
            && outline.entries.map(\.title) == ["Workspace.Tools", "Report", "Label", "Report", "Format", "Build", "Open", "Pair"]
            && outline.entries.map(\.depth) == [0, 1, 2, 2, 2, 2, 2, 1]
            && outline.entries[2].kind == .property && outline.scopes.first?.end == source.length
            && outline.entries.first?.offset == source.range(of: "namespace").location, "csharp-outline")
        let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
        let numbers = tokens.filter { $0.kind == .number }.map { source.substring(with: $0.range) }
        try need(strings.contains { $0.hasPrefix("@\"One ") && $0.contains("with }") }
            && strings.contains { $0.hasPrefix("$$") && $0.contains("{ordinary}") }
            && strings.contains { $0.hasPrefix("$@") && $0.hasSuffix("\"\"remaining\"\"\"") }
            && strings.contains { $0.contains("record Hidden") }
            && numbers == ["0b10_11", "0xAB_CL"], "csharp-literal-lexing")
        let braces = #"class Example { string Text = @"}"; }"#
        let bracket = (braces as NSString).range(of: "{")
        try need(EditorBracketNavigation.matching.plan(text: braces, selection: bracket, language: .csharp)
            == .select(.init(location: braces.utf16.count - 1, length: 0)), "csharp-bracket-navigation")
        let code = "    public void M() {"
        let preferences = EditorIndentationPreferences(columns: 4, insertion: .spaces, continuesIndentation: true)
        let plan = EditorIndentation.plan(.newline, text: code, selection: r(code.utf16.count),
            preferences: preferences, maximumBytes: 1024, language: .csharp)
        guard case .replace(let replacement) = plan,
              case .tokens(let terminal) = TextSyntax.color("0", language: .csharp) else { throw Failure(stage: "csharp-return") }
        try need(replacement.text == "\n        " && terminal.count == 1 && terminal.first?.kind == .number
            && TextSyntaxLanguage.csharp.lineCommentStyle == .slash
            && EditorOpeningSupport.syntax(forFilename: "script.csx") == .csharp
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Program.cs") == .csharp,
            "csharp-editor-support")

        let names = #"""
            #define Render
            #region @event
            class Report {
                void @event() {}
                void Render() { @event(); RenderAgain(); }
                string Text = $@"{Render()} @event";
                string Raw = """Render @event""";
                void Ren\u0064er() {}
                void \u0052ender() {}
                // Render @event
            }
            #endregion
            """#
        let nameSource = names as NSString
        let verbatim = nameSource.range(of: "@event()")
        let escaped = nameSource.range(of: #"Ren\u0064er"#)
        guard case .tokens(let nameTokens) = TextSyntax.color(names, language: .csharp),
              let selected = EditorCodeNameSearch.identifier(in: nameSource, at: r(verbatim.location),
                language: .csharp, tokens: nameTokens) else { throw Failure(stage: "csharp-code-names") }
        let query = EditorCodeNameSearch(language: .csharp, origin: selected, tokens: nameTokens, lines: .init(names))
        let index = EditorCodeNameSearch.Index(language: .csharp, tokens: nameTokens, lines: .init(names))
        let matches = EditorCodeNameSearch.occurrences(of: "Render", in: names, using: index,
            limit: EditorCodeNameSearch.maximumMatches, cancelled: { false })
        try need(nameSource.substring(with: selected) == "@event"
            && query.find(in: names, cancelled: { false })?.matches.map(\.line) == [4, 5]
            && matches?.matches.map(\.line) == [5]
            && EditorCodeNameSearch.identifier(in: nameSource, at: r(escaped.location + 1), language: .csharp, tokens: nameTokens) == nil
            && EditorCodeNameSearch.identifier(in: nameSource, at: NSRange(location: selected.location + 1, length: selected.length - 1),
                language: .csharp, tokens: nameTokens) == nil,
            "C# names keep the verbatim prefix and skip escaped fragments, directives, comments and literals")

        let separated = "Render\u{2028}\u{2003}#region Render\nRender()"
        guard case .tokens(let separatedTokens) = TextSyntax.color(separated, language: .csharp) else {
            throw Failure(stage: "csharp-code-name-line-separator")
        }
        let separatedIndex = EditorCodeNameSearch.Index(language: .csharp, tokens: separatedTokens, lines: .init(separated))
        let separatedMatches = EditorCodeNameSearch.occurrences(of: "Render", in: separated, using: separatedIndex,
            limit: EditorCodeNameSearch.maximumMatches, cancelled: { false })
        try need(separatedMatches?.matches.map(\.offset) == [0, (separated as NSString).range(of: "Render()").location],
            "A directive after C# Unicode whitespace stays out of code-name search")
    }

    private static func verifyPowerShellSyntaxModel() throws {
        let draft = #"""
            #!/usr/bin/env pwsh
            <#
            function HiddenComment { }
            #>
            FUNCTION Script:Get-Report([string] $Name)
            {
                $data = @"
            class HiddenHereString { }
            Expression: $(Write-Output "nested ) }")
            Variable: ${env:ProgramFiles(x86)}
            "@
                $verbatim = @'
            function HiddenVerbatim { }
            '@
                $value = “Ask $($Name + " with ) ") ""quoted"" followed”
                $escaped = ${name`}}
                $amount = 2.5
                $bound = 0x10Gb
                $exponent = 1.25e-3D
                Write-Output -InputObject $data
                Filter Filter-Report { $true }
            }
            class Report : BaseReport {
                [string] $Label = 'it''s a } literal'
            }
            """#
        let source = draft as NSString
        let syntax = TextSyntax.color(draft, language: .powershell)
        guard case .tokens(let tokens) = syntax,
              let pairs = EditorDelimiterWalk.capture(in: draft, syntax: syntax, cancelled: { false })
        else { throw Failure(stage: "powershell-tokens") }
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .powershell,
            lines: .init(draft), preparedDelimiters: pairs, cancelled: { false })
        try need(outline.availability == .ready && outline.entries.map(\.title) == ["Script:Get-Report", "Filter-Report", "Report"]
            && outline.entries.map(\.depth) == [0, 1, 0] && outline.scopes.count == 3
            && outline.entries[0].parametersOffset == source.range(of: "(").location, "powershell-outline")
        let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
        let properties = tokens.filter { $0.kind == .property }.map { source.substring(with: $0.range) }
        let numbers = tokens.filter { $0.kind == .number }.map { source.substring(with: $0.range) }
        try need(strings.count == 4 && strings[0].contains("nested ) }") && strings[0].hasSuffix("\"@")
            && strings[1].contains("HiddenVerbatim") && strings[2].hasSuffix("followed”")
            && properties.contains("-InputObject") && properties.contains("${name`}}")
            && numbers == ["2.5", "0x10Gb", "1.25e-3D"], "powershell-lexing")
        let braces = #"{ $literal = '}' }"#
        try need(EditorBracketNavigation.matching.plan(text: braces, selection: .init(location: 0, length: 1), language: .powershell)
            == .select(.init(location: braces.utf16.count - 1, length: 0)), "powershell-bracket-navigation")
        let code = "function Get-Report {"
        let preferences = EditorIndentationPreferences(columns: 4, insertion: .spaces, continuesIndentation: true)
        let plan = EditorIndentation.plan(.newline, text: code, selection: r(code.utf16.count),
            preferences: preferences, maximumBytes: 1024, language: .powershell)
        guard case .replace(let replacement) = plan else { throw Failure(stage: "powershell-return") }
        try need(replacement.text == "\n    " && TextSyntaxLanguage.powershell.lineCommentStyle == .hash
            && TextSyntaxLanguage.detected(in: draft) == .powershell
            && EditorOpeningSupport.syntax(forFilename: "Profile.ps1") == .powershell
            && EditorOpeningSupport.syntax(forFilename: "Module.psd1") == .powershell
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Module.psm1") == .powershell,
            "powershell-editor-support")
        try verifyPowerShellCallParameterModel()
    }

    private static func verifyPowerShellCallParameterModel() throws {
        let rows = [
            "function Get-Sample([string] $Name, [int] $Count = 2) { $Name }",
            "function Get-Report {", "  [CmdletBinding()]",
            "  param([Parameter(Mandatory=$true)][string] $Path, [switch] $Quiet)",
            "  Write-Output $Path", "}",
            "$here = @'", "Get-Report -Quiet # hidden", "'@",
            "get-sample -COUNT 7",
            "Get-Report -Quiet:$true",
            "Get-Report -P 'Value'",
            "Get-Report -Quiet | Write-Output",
            "function Other {", "  Get-Report -Quiet", "}",
            "Unknown-Command -Quiet",
        ]
        for newline in ["\n", "\r\n"] {
            let draft = rows.joined(separator: newline), syntax = TextSyntax.color(draft, language: .powershell)
            guard case .tokens(let tokens) = syntax,
                  let pairs = EditorDelimiterWalk.capture(in: draft, syntax: syntax, language: .powershell, cancelled: { false })
            else { throw Failure(stage: "powershell-command-signatures-lexing") }
            let lines = EditorLineIndex(draft), source = draft as NSString
            let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .powershell,
                lines: lines, preparedDelimiters: pairs, cancelled: { false })
            func help(_ line: Int, at marker: String) throws -> EditorCallParameterQuery? {
                guard let row = lines.contentRange(at: line - 1) else { throw Failure(stage: "powershell-command-line") }
                let match = source.range(of: marker, options: .literal, range: row)
                guard match.location != NSNotFound else { throw Failure(stage: "powershell-command-caret") }
                return EditorCallParameterQuery(text: draft, tokens: tokens, outline: outline, language: .powershell,
                    caret: match.location + 1)
            }
            let inline = try help(10, at: "-COUNT")?.matches(cancelled: { false })
            try need(inline?.name == "Get-Sample" && inline?.argument == nil
                && inline?.candidates.first?.signature == "Get-Sample ([string] $Name, [int] $Count = 2)"
                && inline?.candidates.first?.parameter == "[int] $Count = 2"
                && inline?.candidates.first?.entry.line == 1, "powershell-inline-named-parameters")
            let standard = try help(11, at: "-Quiet")?.matches(cancelled: { false })
            try need(standard?.candidates.first?.signature == "Get-Report ([Parameter(Mandatory=$true)][string] $Path, [switch] $Quiet)"
                && standard?.candidates.first?.parameter == "[switch] $Quiet" && standard?.candidates.first?.entry.line == 2,
                "powershell-advanced-param-and-switch")
            try need(try help(12, at: "-P")?.matches(cancelled: { false })?.candidates.first?.parameter == nil
                && help(8, at: "-Quiet")?.matches(cancelled: { false }) == nil
                && help(13, at: "Write-Output")?.matches(cancelled: { false }) == nil
                && help(15, at: "-Quiet")?.matches(cancelled: { false }) == nil
                && help(17, at: "-Quiet")?.matches(cancelled: { false }) == nil,
                "powershell-reference-does-not-guess")
            try need(try help(11, at: "-Quiet")?.matches(includeArgumentTemplates: true, cancelled: { false }) == nil
                && help(11, at: "-Quiet")?.matches(cancelled: { true }) == nil,
                "powershell-nonempty-and-cancelled-calls-refuse-insertion")
        }
        try verifyPowerShellRequiredArguments()
    }

    private static func verifyPowerShellRequiredArguments() throws {
        let declaration = #"""
        function Get-Report {
            [CmdletBinding()]
            param(
                [Parameter(Mandatory, Position = 0)] [string] $Path,
                [Parameter(Mandatory = $true)] [int] $Index,
                [Parameter(Mandatory = $false)] [int] $Limit = 5,
                [switch] $Quiet
            )
            Write-Output $Path
        }

        """#
        let eligible = declaration + "\nGet-Report \t"
        let end = (eligible as NSString).length
        let fixture = Fixture("PowerShell parameter block", value: try value(eligible), selection: r(end))
        defer { fixture.owner.finishClose() }
        fixture.owner.selectLanguage(.powershell)
        let generation = fixture.surface.generation
        let input = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: generation, text: eligible,
            format: fixture.surface.documentFormat, language: .powershell)
        guard case .presentation(let presentation) = EditorPreparationOwner.prepare(input, .init()),
              fixture.surface.present(presentation, for: generation),
              fixture.surface.canShowCallParameters,
              let query = fixture.surface.callParameterQuery(),
              let prepared = query.matches(includeArgumentTemplates: true, cancelled: { false }),
              let template = prepared.candidates.first?.argumentTemplate, let range = prepared.emptyArguments else {
            throw Failure(stage: "powershell-native-body-parameter-entry-point")
        }
        try need(prepared.candidates.first?.entry.parametersOffset == nil && range == r(end - 2, 2)
            && template.text == " -Path <#Path#> -Index <#Index#>", "powershell-only-declared-mandatory-values")
        let text = template.text as NSString
        var fields = template.positions(startingAt: range.location)
        try need(text.substring(with: r(fields.current.location - range.location, fields.current.length)) == "<#Path#>",
            "powershell-first-editable-field")
        let second = fields.step(forward: true)
        let finished = fields.step(forward: true)
        try need(!second.finished && text.substring(with: r(second.selection.location - range.location, second.selection.length)) == "<#Index#>"
            && finished.finished && finished.selection.location == range.location + text.length,
            "powershell-tab-exit-does-not-skip-past-the-line")

        for draft in [eligible.replacingOccurrences(of: "Mandatory, Position = 0", with: "Mandatory, ParameterSetName = 'File'"),
                      eligible.replacingOccurrences(of: "Mandatory = $true", with: "Manda tory = $true"),
                      eligible.replacingOccurrences(of: "[int] $Index", with: "[switch] $Index"),
                      eligible.replacingOccurrences(of: "    Write-Output", with: "    dynamicparam {} \n    Write-Output"),
                      declaration + "\nWrite-Output 8 | # continuation\nGet-Report",
                      declaration + "\nGet-Report -Quiet"] {
            let syntax = TextSyntax.color(draft, language: .powershell)
            let lines = EditorLineIndex(draft)
            guard case .tokens(let tokens) = syntax,
                  let pairs = EditorDelimiterWalk.capture(in: draft, syntax: syntax, language: .powershell, cancelled: { false })
            else { throw Failure(stage: "powershell-required-refusal-fixture") }
            let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .powershell,
                lines: lines, preparedDelimiters: pairs, cancelled: { false })
            let query = EditorCallParameterQuery(text: draft, tokens: tokens, outline: outline,
                language: .powershell, caret: (draft as NSString).length)
            try need(query.matches(includeArgumentTemplates: true, cancelled: { false }) == nil,
                "powershell-withhold-unchecked-parameters-or-call")
        }
    }

    private static func verifyFSharpSyntaxModel() throws {
        let draft = #"""
            namespace Workspace.Tools

            (* A literal "*)" does not close this comment.
                (* nested *)
                let HiddenComment = 42
            *)
            module Reports =
                #if DEBUG
                type Report<'T>(value: 'T) =
                    member self.Value = value
                let ``with spaces`` = @"A ""quote"" and }"
                let item = $$"""literal {brace}, interpolation {{"quoted }"}}"""
                let byte = '\x41'B
                let range = [1..2]
                let money = 1.25e-3M
                let multiply = (*) 2 3
                #endif
            """#
        let source = draft as NSString
        let syntax = TextSyntax.color(draft, language: .fsharp)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "fsharp-lexing") }
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .fsharp,
            lines: .init(draft), cancelled: { false })
        try need(outline.availability == .ready && outline.entries.map(\.title) ==
            ["Workspace.Tools", "Reports", "Report", "self.Value", "``with spaces``", "item", "byte", "range", "money", "multiply"]
            && outline.entries.map(\.depth) == [0, 0, 1, 2, 1, 1, 1, 1, 1, 1], "fsharp-outline")
        let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
        let comments = tokens.filter { $0.kind == .comment }.map { source.substring(with: $0.range) }
        let numbers = tokens.filter { $0.kind == .number }.map { source.substring(with: $0.range) }
        try need(strings.count == 4 && strings[1].hasPrefix("@\"A") && strings[2].hasPrefix("$$")
            && strings[2].contains("quoted }") && strings[3] == #"'\x41'B"#
            && comments.count == 1 && comments[0].contains("HiddenComment")
            && numbers == ["1", "2", "1.25e-3M", "2", "3"], "fsharp-strings-and-comments")
        let braces = #"["]"; (* ] *) 1]"#
        try need(EditorBracketNavigation.matching.plan(text: braces, selection: .init(location: 0, length: 1), language: .fsharp)
            == .select(.init(location: braces.utf16.count - 1, length: 0)), "fsharp-bracket-navigation")
        let preferences = EditorIndentationPreferences(columns: 4, insertion: .spaces, continuesIndentation: true)
        for (code, expected) in [("    let choose =", "\n        "), ("    | Value x ->", "\n        "),
                                 ("    let text = \"word =\"", "\n    "), ("    // let ignored =", "\n    ")] {
            let plan = EditorIndentation.plan(.newline, text: code, selection: r(code.utf16.count),
                preferences: preferences, maximumBytes: 1024, language: .fsharp)
            guard case .replace(let replacement) = plan else { throw Failure(stage: "fsharp-return") }
            try need(replacement.text == expected, "fsharp-return-indent")
        }
        try need(TextSyntaxLanguage.fsharp.lineCommentStyle == .slash
            && EditorOpeningSupport.syntax(forFilename: "Library.fs") == .fsharp
            && EditorOpeningSupport.syntax(forFilename: "Library.fsi") == .fsharp
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Example.fsx") == .fsharp
            && EditorOpeningSupport.syntax(forFilename: "Library.fsproj") == .xml, "fsharp-file-support")
    }

    private static func verifyHaskellSyntaxModel() throws {
        let draft = #"""
            #!/usr/bin/env -S runghc
            {-# LANGUAGE DataKinds #-}
            {- Outer {- Nested -}
            data Hidden = Hidden
            -}
            module Workspace.Reports where
            import qualified Data.Text as Text
            data Result = Found | Missing
            newtype Count = Count Int
            class Named a where
                label :: a -> String
            render' :: Result -> String
            render' input = case input of
                Found -> "continued \
                          \text ]"
                Missing -> ['}', '\x5d']
            step = 0xFF --> 0o17 |-- 2.5e-3
            range = [1..2] -- ordinary
            """#
        let syntax = TextSyntax.color(draft, language: .haskell)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "haskell-lexing") }
        let source = draft as NSString
        func texts(_ kind: TextSyntaxToken.Kind) -> [String] {
            tokens.filter { $0.kind == kind }.map { source.substring(with: $0.range) }
        }
        let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .haskell,
            lines: .init(draft), cancelled: { false })
        try need(outline.availability == .ready && outline.entries.map(\.title) ==
            ["Workspace.Reports", "Result", "Count", "Named", "label", "render'", "step", "range"]
            && outline.entries.map(\.depth) == [0, 0, 0, 0, 1, 0, 0, 0], "haskell-outline")
        let strings = texts(.string), comments = texts(.comment), punctuation = texts(.punctuation)
        try need(strings.count == 3 && strings[0].contains("\n") && strings[0].hasSuffix("text ]\"")
            && strings[1] == "'}'" && strings[2] == #"'\x5d'"#
            && comments.count == 4 && comments.contains { $0.contains("Hidden") }
            && punctuation.contains("-->") && punctuation.contains("|--")
            && texts(.number) == ["0xFF", "0o17", "2.5e-3", "1", "2"], "haskell-gaps-and-comments")
        let braces = #"["]"; {- ] -} ']']"#
        try need(EditorBracketNavigation.matching.plan(text: braces, selection: .init(location: 0, length: 1), language: .haskell)
            == .select(.init(location: braces.utf16.count - 1, length: 0)), "haskell-bracket-navigation")
        let preferences = EditorIndentationPreferences(columns: 2, insertion: .spaces, continuesIndentation: true)
        let code = "    main = do"
        let plan = EditorIndentation.plan(.newline, text: code, selection: r(code.utf16.count),
            preferences: preferences, maximumBytes: 1024, language: .haskell)
        guard case .replace(let indentation) = plan else { throw Failure(stage: "haskell-indent") }
        let header = "module Report where"
        try need(indentation.text == "\n      " && EditorIndentation.plan(.newline, text: header,
            selection: r(header.utf16.count), preferences: preferences, maximumBytes: 1024, language: .haskell) == .native,
            "haskell-layout-indentation")
        guard let style = TextSyntaxLanguage.haskell.lineCommentStyle,
            case .replace(let comment) = EditorLineCommands.plan(.toggleLineComment(style), text: "--> operation",
                selection: r(0), maximumBytes: 1024),
            case .replace(let uncomment) = EditorLineCommands.plan(.toggleLineComment(style), text: "-- --> operation",
                selection: r(0), maximumBytes: 1024) else { throw Failure(stage: "haskell-line-comment") }
        try need(comment.text == "-- --> operation" && uncomment.text == "--> operation"
            && TextSyntaxLanguage.detected(in: draft) == .haskell
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Library.hs") == .haskell
            && EditorOpeningSupport.syntax(forFilename: "Literate.lhs") == .plain, "haskell-file-support")
    }

    private static func verifyOCamlSyntaxModel() throws {
        let text = #"""
            #!/usr/bin/env ocaml
            module type Reports = sig
              type ('a, 'b) t
              val visit' : ('a, 'b) t -> 'a
            end
            (* "*)" {note| *) |note} (* nested [ ] *) let hidden_word = 0 *)
            let rec advance' = function
              | Some value -> value
            let payload = {body| quote " [ ] |other} (* ignored *) |body}
            let escaped = '\x41'
            let amount = 0b1010l + 0x1.fp2 + 2.5e-3 + 1_024L
            let range = [1..2]
            """#
        let syntax = TextSyntax.color(text, language: .ocaml), source = text as NSString
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "ocaml-lexing") }
        func values(_ kind: TextSyntaxToken.Kind) -> [String] {
            tokens.filter { $0.kind == kind }.map { source.substring(with: $0.range) }
        }
        let strings = values(.string), comments = values(.comment)
        try need(strings.count == 2 && strings.first?.contains("|other}") == true && strings.last == #"'\x41'"#
            && comments.count == 2 && comments.last?.contains("hidden_word") == true,
            "ocaml-comments-and-literals")
        try need(values(.number) == ["0b1010l", "0x1.fp2", "2.5e-3", "1_024L", "1", "2"] && values(.type).contains("'a"),
            "ocaml-numbers-and-type-variables")
        let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .ocaml,
            lines: .init(text), cancelled: { false })
        try need(outline.entries.map(\.title) == ["Reports", "t", "visit'", "advance'", "payload", "escaped", "amount", "range"]
            && outline.entries.map(\.depth) == [0, 1, 1, 0, 0, 0, 0, 0], "ocaml-outline")
        let brackets = #"[{tag| ] |tag}; (* hidden ] *) 1]"#
        try need(EditorBracketNavigation.matching.plan(text: brackets, selection: .init(location: 0, length: 1), language: .ocaml)
            == .select(.init(location: brackets.utf16.count - 1, length: 0)), "ocaml-brackets")
        let preferences = EditorIndentationPreferences(columns: 2, insertion: .spaces, continuesIndentation: true)
        for (line, expected) in [("  let sort =", "\n    "), ("  module M = struct", "\n    "),
                                 ("  | Some x ->", "\n    "), (#"  let s = "sig""#, "\n  ")] {
            let plan = EditorIndentation.plan(.newline, text: line, selection: r(line.utf16.count), preferences: preferences,
                maximumBytes: 1024, language: .ocaml)
            guard case .replace(let indentation) = plan else { throw Failure(stage: "ocaml-return") }
            try need(indentation.text == expected, "ocaml-return-indent")
        }
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "Library.mli") == .ocaml
            && EditorOpeningSupport.syntax(forFilename: "Library.ml") == .ocaml
            && EditorOpeningSupport.syntax(forFilename: "Library.m") == .objectiveC
            && TextSyntaxLanguage.detected(in: text) == .ocaml && TextSyntaxLanguage.ocaml.lineCommentStyle == nil,
            "ocaml-file-support")
    }

    private static func verifyLaTeXSyntaxModel() throws {
        let text = #"""
            \documentclass{article}
            \begin{document}
            % \section{Ignored title}
            \section[Short {]}]{Overview {A} \%}
            \subsection*{
              Long % ignored title fragment
              heading}
            \newcommand{\macro}{\section{Not a direct heading}}
            \verb*| \section{Literal inline} % } |
            \begin{verbatim}
              { \section{Literal block} % [
            \end{verbatim}
            \begin{comment}
              \section{Hidden block}
            \end{comment}
            \section{Results}
            \end{document}
            """#
        let source = text as NSString
        let syntax = TextSyntax.color(text, language: .latex)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "latex-lexing") }
        func values(_ kind: TextSyntaxToken.Kind) -> [String] {
            tokens.filter { $0.kind == kind }.map { source.substring(with: $0.range) }
        }
        try need(values(.keyword).contains(#"\documentclass"#)
            && values(.string).contains(#"\%"#)
            && values(.string).contains(where: { $0.contains("Literal inline") })
            && values(.string).contains(where: { $0.contains("Literal block") })
            && values(.comment).contains(where: { $0.contains("Hidden block") }), "latex-controls-and-literal-text")
        let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .latex,
            lines: .init(text), cancelled: { false })
        try need(outline.entries.map(\.title) == [#"Overview {A} \%"#, "Long heading", "Results"]
            && outline.entries.map(\.depth) == [0, 1, 0] && outline.scopes.count == 3, "latex-section-outline")
        let brackets = #"{\verb|}| \} value}"#
        try need(EditorBracketNavigation.matching.plan(text: brackets, selection: .init(location: 0, length: 1), language: .latex)
            == .select(.init(location: brackets.utf16.count - 1, length: 0)), "latex-brackets")
        let preferences = EditorIndentationPreferences(columns: 2, insertion: .spaces, continuesIndentation: true)
        let open = #"  \begin{itemize}"#
        let paired = open + #"  \end{itemize}"#
        let literal = "  \\begin{verbatim}\n  \\begin{itemize}"
        for (body, caret, expected) in [(open, open.utf16.count, "\n    "), (paired, open.utf16.count, "\n    \n  "),
                                        (literal, literal.utf16.count, "\n  ")] {
            let plan = EditorIndentation.plan(.newline, text: body, selection: r(caret), preferences: preferences,
                maximumBytes: 1024, language: .latex)
            guard case .replace(let indentation) = plan else { throw Failure(stage: "latex-return") }
            try need(indentation.text == expected, "latex-environment-indent")
        }
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "Notes.tex") == .latex
            && EditorOpeningSupport.syntax(forFilename: "Macros.sty") == .latex
            && EditorOpeningSupport.syntax(forFilename: "Article.cls") == .latex, "latex-file-support")
    }

    private static func verifyProseMarkupModel() throws {
        let asciiDoc = """
            = Notes 🧪
            :toc: left

            == Setup
            Run `verify` locally.

            [source,text]
            ----
            === This line is literal
            ----

            // A generated comment
            ////
            == Hidden in a comment
            ////

            === Details
            include::generated-external.adoc[]
            """
        let rst = """
            ================
            Notes 🧪
            ================

            Setup
            -----
            Try ``verify``.

            .. code-block:: text

               Source only
               ===========

            Details
            -------

            .. _stable-target: https://example.test/
            """
        for (filename, language, text, depths) in [
            ("Guide.ASCIIDOC", TextSyntaxLanguage.asciidoc, asciiDoc, [0, 1, 2]),
            ("README.RST", .restructuredText, rst, [0, 1, 1]),
        ] {
            let lines = EditorLineIndex(text)
            let (syntax, outline) = EditorProseMarkupSyntax.prepare(text, language: language, lines: lines, cancelled: { false })
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "prose-markup-tokens") }
            try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: filename) == language
                && EditorOpeningSupport.syntax(forFilename: filename) == language
                && EditorDocumentPreview.Format(language) == nil, "prose-markup-source-only-opening")
            try need(outline.availability == .ready && outline.entries.map(\.title) == ["Notes 🧪", "Setup", "Details"]
                && outline.entries.map(\.depth) == depths && outline.scopes.count == 3, "prose-markup-outline-hierarchy")
            let source = text as NSString
            guard let title = outline.entries.first?.valueRange else { throw Failure(stage: "prose-markup-title") }
            try need(source.substring(with: .init(location: title.lowerBound, length: title.count)) == "Notes 🧪",
                "prose-markup-UTF16-heading")
            let literal = language == .asciidoc ? "=== This line is literal" : "Source only"
            try need(tokens.contains { $0.kind == .string && source.substring(with: $0.range) == literal }
                && tokens.contains { $0.kind == .type }, "prose-markup-inert-directives-and-literals")
            try need(TextSyntax.color(text, language: language) == syntax
                && EditorDocumentOutline.prepare(text: text, syntax: syntax, language: language, lines: lines, cancelled: { false }) == outline,
                "prose-markup-preparation-paths")
        }
        let unfinished = "= Guide\n----\n== Hidden"
        let (syntax, outline) = EditorProseMarkupSyntax.prepare(unfinished, language: .asciidoc,
            lines: .init(unfinished), cancelled: { false })
        try need(outline.availability == .limited && outline.entries.map(\.title) == ["Guide"]
            && outline.scopes.isEmpty && syntax == TextSyntax.color(unfinished, language: .asciidoc),
            "prose-markup-incomplete-fence")
        try need(TextSyntax.color(rst, language: .restructuredText, cancelled: { true }) == .plain(.cancelled),
            "prose-markup-cancellation")
    }

    private static func verifyBibTeXSyntaxModel() throws {
        let text = #"""
          Generated collection • mail@example.test
          % @book{not-in-the-outline,
          @STRING{press = "Generated Press"}
          @comment{ @article{hidden, title = {Ignored}} }
          @book{smith:2024,
            title = {A {Nested} "Title" with 100% text},
            publisher = press # " Editions",
            year = 2024,
          }
          @ARTICLE(second,
            title = "An {"internal quote"} and @literal marker",
            note = {Nested {TeX} value},
          )
          @online{website}
          """#
        let source = text as NSString
        let syntax = TextSyntax.color(text, language: .bibtex)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "bibtex-lexing") }
        func values(_ kind: TextSyntaxToken.Kind) -> [String] {
            tokens.filter { $0.kind == kind }.map { source.substring(with: $0.range) }
        }
        try need(values(.keyword) == ["@STRING", "@book", "@ARTICLE", "@online"]
            && values(.type) == ["smith:2024", "second", "website"]
            && values(.property).contains("publisher") && values(.number) == ["2024"]
            && values(.literal).contains("press") && values(.string).contains(where: { $0.contains("100% text") })
            && values(.string).contains(where: { $0.contains("@literal marker") })
            && values(.comment).contains(where: { $0.contains("@article{hidden") }), "bibtex-entry-and-literal-highlighting")
        let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .bibtex,
            lines: .init(text), cancelled: { false })
        try need(outline.entries.map(\.title) == ["smith:2024", "second", "website"]
            && outline.scopes.count == 3 && outline.scopes[0].end < outline.scopes[1].entry.offset,
            "bibtex-citation-outline")
        guard let titleRange = outline.entries.first?.valueRange else { throw Failure(stage: "bibtex-key-range") }
        try need(source.substring(with: .init(location: titleRange.lowerBound, length: titleRange.count)) == "smith:2024", "bibtex-exact-key")
        let opener = source.range(of: "(second").location
        let closing = source.range(of: ")\n@online").location
        try need(EditorBracketNavigation.matching.plan(text: text, selection: .init(location: opener, length: 1), language: .bibtex)
            == .select(.init(location: closing, length: 0)), "bibtex-parentheses-around-the-entry")
        let preferences = EditorIndentationPreferences(columns: 2, insertion: .spaces, continuesIndentation: true)
        for (body, caret, expected) in [("  @book{key,}", 12, "\n    \n  "), ("  @article(entry,", 17, "\n    "),
                                        ("  % @book{literal,", 18, "\n  ")] {
            let plan = EditorIndentation.plan(.newline, text: body, selection: r(caret), preferences: preferences,
                maximumBytes: 1024, language: .bibtex)
            guard case .replace(let indentation) = plan else { throw Failure(stage: "bibtex-return") }
            try need(indentation.text == expected, "bibtex-entry-indent")
        }
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "References.bib") == .bibtex
            && EditorOpeningSupport.syntax(forFilename: "References.BIB") == .bibtex, "bibtex-file-support")
    }

    private static func verifyGettextSyntaxModel() throws {
        let text = #"""
            msgid ""
            msgstr ""
            "Content-Type: text/plain; charset=UTF-8\n"

            #, c-format, fuzzy
            #| msgid "Previous"
            msgctxt "Toolbar"
            msgid ""
            "Open "
            "\"Generated\" 🔎"
            msgstr "Ouvrir"

            msgid "One file"
            msgid_plural "%d files"
            msgstr[0] ""
            "Un fichier"
            msgstr[1] ""

            #~ msgid "Retired"
            #~ msgstr "Unused"
            msgid "Saved" " text"
            msgstr "Texte enregistré"
            """#
        let lines = EditorLineIndex(text)
        let (syntax, outline) = EditorGettextSyntax.prepare(text, lines: lines, cancelled: { false })
        try need(outline.availability == .ready && outline.entries.map(\.title)
            == [#"Open \"Generated\" 🔎 · Toolbar · Needs Review"#, "One file · Untranslated", "Saved text"],
            "gettext-current-entries-and-translation-status")
        let source = text as NSString
        let translations = ["Ouvrir", "\"\n\"Un fichier", "Texte enregistré"]
        try need(zip(outline.entries, translations).allSatisfy { entry, translation in
            entry.offset == source.range(of: translation).location
        }, "gettext-outline-targets-the-translation")
        try need(TextSyntax.color(text, language: .gettext) == syntax
            && EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .gettext, lines: lines, cancelled: { false }) == outline,
            "gettext-shared-preparation")
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "gettext-lexing") }
        let comments = tokens.filter { $0.kind == .comment }.map { source.substring(with: $0.range) }
        try need(comments.contains(#"#| msgid "Previous""#) && comments.contains(#"#~ msgid "Retired""#),
            "gettext-previous-and-obsolete-lines")
        let broken = text + "\n\nmsgid \"Interrupted\"\nmsgstr \"open"
        let prefix = EditorGettextSyntax.prepare(broken, lines: .init(broken), cancelled: { false }).1
        try need(prefix.availability == .limited && prefix.entries == outline.entries
            && TextSyntax.color(text, language: .gettext, cancelled: { true }) == .plain(.cancelled),
            "gettext-malformed-tail-and-cancellation")
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "fr.PO") == .gettext
            && EditorOpeningSupport.syntax(forFilename: "Translations.pot") == .gettext, "gettext-file-support")
    }

    private static func verifyPHPSyntaxModel() throws {
        let text = #"""
            <main title="class Outside { function never() {} }">📁</main>
            <?xml version="1.0"?>
            <?php
            namespace Traverse\Fixture;
            use function Shared\imported;
            #[Fixture('function attributeText() {}')]
            final class Library {
                /** Test PHP end marker ?> within a block comment. */
                public function &réviser() {
                    $display = "Value: {$fields["function interpolation() {}"]}";
                    $message = <<<'TEXT'
                        function inString() { return 'fake'; }
                        TEXT;
                    return [$display, 0xFF, .5e2, 2_000, 0b10, null, $message];
                }
            }
            $name = Library::class;
            $anonymous = new class extends Library {};
            // This comment ends with the PHP block. ?> function outsideAgain() {}
            <?= $label ?>
            <?PHP
            interface Source {
                public function label(): string;
            }
            """#
        let lines = EditorLineIndex(text), source = text as NSString
        let syntax = TextSyntax.color(text, language: .php)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "php-lexing") }
        let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .php, lines: lines, cancelled: { false })
        let names = [#"Traverse\Fixture"#, "Library", "réviser", "Source", "label"]
        try need(outline.availability == .ready && outline.entries.map(\.title) == names
            && outline.entries.map(\.depth) == [0, 1, 2, 1, 2], "php-nested-declarations")
        try need(outline.entries.allSatisfy { entry in
            let name = NSRange(location: entry.offset, length: entry.title.utf16.count)
            return source.substring(with: name) == entry.title && lines.location(at: entry.offset)?.line == entry.line
        }, "php-exact-utf16-targets")
        let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
        let comments = tokens.filter { $0.kind == .comment }.map { source.substring(with: $0.range) }
        let numbers = tokens.filter { $0.kind == .number }.map { source.substring(with: $0.range) }
        try need(strings.count == 3 && strings[1].contains("function interpolation()")
            && strings[2].contains("function inString()") && strings[2].hasSuffix("TEXT")
            && comments.count == 2 && comments[0].contains("?>") && !comments[1].contains("?>")
            && numbers == ["0xFF", ".5e2", "2_000", "0b10"], "php-strings-comments-and-numbers")
        try need(tokens.filter { $0.kind == .property }.map { source.substring(with: $0.range) }.contains("$label")
            && TextSyntaxLanguage.detected(in: "<?php\necho 1;") == .php
            && TextSyntaxLanguage.detected(in: "<?phpout") != .php
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Index.PHP") == .php
            && EditorOpeningSupport.syntax(forFilename: "settings.phtml") == .php
            && TextSyntaxLanguage.php.lineCommentStyle == nil, "php-template-file-support")
        let unfinished = "<?php\nfunction Ready() {}\n\u{24}literal = <<<END\nfunction ignored() {}"
        let partial = EditorDocumentOutline.prepare(text: unfinished, syntax: TextSyntax.color(unfinished, language: .php),
            language: .php, lines: .init(unfinished), cancelled: { false })
        try need(partial.entries.map(\.title) == ["Ready"]
            && TextSyntax.color(text, language: .php, cancelled: { true }) == .plain(.cancelled), "php-unterminated-and-cancelled")

        let mixed = #"""
            <p title="outside(html)">[plain]</p>
            <?php
            if ($ready) { ?>
                <p>} [outside] {</p>
            <?php
                $literal = "{ in a string ]"; // } in a comment
                echo 1;
            } ?>
            """#
        let mixedSource = mixed as NSString
        let start = mixedSource.range(of: "{ ?>").location, end = mixedSource.range(of: "} ?>").location
        let matches = EditorBracketNavigation.matching
        try need(matches.plan(text: mixed, selection: .init(location: start, length: 0), language: .php)
            == .select(.init(location: end, length: 0)), "php-matching-across-template-text")
        for delimiter in ["(html)", "[outside]", "{ in a string", "} in a comment"] {
            let offset = mixedSource.range(of: delimiter).location
            try need(matches.plan(text: mixed, selection: .init(location: offset, length: 1), language: .php)
                == .refused(.noMatchingBracket), "php-ignores-noncode-brackets")
        }
        let mixedSyntax = TextSyntax.color(mixed, language: .php)
        let captured = EditorDelimiterWalk.capture(in: mixed, syntax: mixedSyntax, language: .php, cancelled: { false })
        let mixedLines = EditorLineIndex(mixed)
        let folds = EditorFoldIndex(captured?.pairs ?? [], scopes: [], lines: mixedLines, text: mixed)
        try need(captured?.matches.matchingOffsets(at: .init(location: end, length: 1))?.1 == start
            && folds.byLine.values.map(\.opening.location) == [start], "php-highlight-and-fold-actual-braces")
        try need(EditorBracketPairing.plan("{", prefix: "<?php\nif ($ready) ", next: nil, ownsNextClose: false,
            language: .php, enabled: true) == .insert("{}", 125)
            && EditorBracketPairing.plan("{", prefix: "<?php echo 1; ?>\n<p>", next: nil, ownsNextClose: false,
                language: .php, enabled: true) == .native, "php-auto-pair-only-in-code")
        let ready = "<?php\nif ($ready) {}"
        let position = (ready as NSString).range(of: "{}").location + 1
        try need(EditorIndentation.plan(.newline, text: ready, selection: .init(location: position, length: 0),
            preferences: .fresh, maximumBytes: 128, language: .php) == .replace(.init(range: .init(location: position, length: 0),
                text: "\n    \n", selection: .init(location: position + 5, length: 0))), "php-block-indent")
        try verifyPHPCallParameterModel()
    }

    private static func verifyPHPCallParameterModel() throws {
        let definitions = #"""
            <?php
            function combine(string $name, array $options = ["key" => [1, 2]], int ...$scores): array {
                return [$name, $options, $scores];
            }
            class Hidden { public function combine(string $ignored) {} }
            ?><p title="outside([foo)">Text</p><?php
            """#
        func query(_ snippet: String, prefix: String = "", templates: Bool = false) throws -> EditorCallParameterQuery.Result? {
            let marked = prefix + definitions + "\n" + snippet
            let caret = (marked as NSString).range(of: "¦").location
            try need(caret != NSNotFound, "php-call-caret")
            let text = marked.replacingOccurrences(of: "¦", with: "")
            let syntax = TextSyntax.color(text, language: .php)
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "php-call-lexing") }
            let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .php,
                lines: .init(text), cancelled: { false })
            return EditorCallParameterQuery(text: text, tokens: tokens, outline: outline, language: .php, caret: caret)
                .matches(includeArgumentTemplates: templates, cancelled: { false })
        }
        let named = try query(#"COMBINE(options: ["other" => [1, 2]], name: "Ada¦");"#)
        try need(named?.argument == 2 && named?.candidates.count == 1
            && named?.candidates.first?.parameter == "string $name"
            && named?.candidates.first?.signature.hasPrefix("combine(") == true, "php-call-case-and-named-argument")
        let variadic = try query(#"combine("Ada", [], 1, 2¦);"#)
        try need(variadic?.candidates.first?.parameter == "int ...$scores", "php-call-variadic")
        let spread = try query("combine(...$arguments¦);")
        try need(spread?.candidates.count == 1 && spread?.argument == nil && spread?.candidates.first?.parameter == nil,
                 "php-call-unpacked-argument")
        for unsupported in ["$receiver?-> /* keep */ combine(¦);", "Hidden::combine(¦);",
                            "new /* constructor */ combine(¦);", "$combine(¦);", "#[combine(¦)] class Example {}",
                            #"Other\combine(¦);"#, "?> <p>combine(¦)</p>", "// combine(¦)"] {
            try need(try query(unsupported) == nil, "php-call-refuses-nondirect-call")
        }
        try need(try query("combine(¦);", prefix: "<?php use function Other\\combine; ?>\n") == nil,
            "php-call-refuses-imports")
        let editable = try query("COMBINE( ¦ );", templates: true)
        try need(editable?.emptyArguments?.length == 2 && editable?.candidates.first?.argumentTemplate?.text == "<#$name#>",
            "PHP template has only the required argument")
        for unsupported in ["combine($name¦);", "$this->combine(¦);", "combine(/* review */¦);",
                            "function combine($extra) {}\ncombine(¦);"] {
            try need(try query(unsupported, templates: true) == nil, "PHP template refuses an existing or ambiguous call")
        }
        try need(EditorArgumentTemplate(php: [#"?\Domain\Buffer &$target"#, "int|string $id", "array $extra = [1, 2]",
            "string &...$rest"], defaulted: [2])?.text == "<#$target#>, <#$id#>",
            "PHP type and reference syntax use normal variable fields")
        try need(EditorArgumentTemplate(php: ["string $a = 'default'", "$b"], defaulted: [0]) == nil
            && EditorArgumentTemplate(php: ["#[Flag] $a"], defaulted: []) == nil
            && EditorArgumentTemplate(php: ["$a", "$a"], defaulted: []) == nil,
            "PHP template refuses default-before-required, attributed and repeated declarations")
    }

    private static func verifySSHConfigSyntaxModel() throws {
        let text = #"""
            # Host Ignored
            HoSt = Work-* !Work-guest
                User alice
                ProxyCommand "sftp-gateway # quoted" # trailing comment
            Match user "Míra"
                ForwardAgent no
            Host "unfinished
                Port 22
            Match all
                Include "folder with spaces/*.conf"
            """#
        let lines = EditorLineIndex(text), source = text as NSString
        let syntax = TextSyntax.color(text, language: .sshConfig)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "ssh-config-lexing") }
        let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .sshConfig, lines: lines, cancelled: { false })
        try need(outline.availability == .ready && outline.entries.map(\.title) == ["Host Work-* !Work-guest", "Match user \"Míra\"", "Match all"],
            "ssh-config-host-match-sections")
        try need(outline.entries.map(\.line) == [2, 5, 9]
            && outline.entries.map(\.offset) == [source.range(of: "HoSt").location, source.range(of: "Match user").location,
                source.range(of: "Match all").location], "ssh-config-native-line-offsets")
        try need(outline.scopes.map(\.end) == [source.range(of: "Match user").location, source.range(of: "Host \"unfinished").location,
            source.length], "ssh-config-fold-boundaries")
        let folds = EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: text)
        try need(Set(folds.byLine.keys) == [2, 5, 9], "ssh-config-native-folds")
        try need(tokens.filter { $0.kind == .comment }.map { source.substring(with: $0.range) } == ["# Host Ignored", "# trailing comment"]
            && tokens.filter { $0.kind == .string }.contains { source.substring(with: $0.range) == "\"sftp-gateway # quoted\"" },
            "ssh-config-quoted-and-comment-content")
        try need(EditorOpeningSupport.syntax(forFilename: "SSHD_CONFIG") == .sshConfig
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "ssh_config") == .sshConfig
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "config") == nil
            && TextSyntaxLanguage.sshConfig.lineCommentStyle == .hash
            && TextSyntax.color(text, language: .sshConfig, cancelled: { true }) == .plain(.cancelled), "ssh-config-filename-and-control")
    }

    private static func verifySystemdUnitSyntaxModel() throws {
        let fixture = #"""
            [Unit]
            Description=Generated service
            ; This line is a comment
            [Service]
            Environment=FIRST=one \
            # Comment within the continued value
                [Not a section]
            Invalid: not an assignment
            RestartSec=20
            [Install]
            WantedBy=multi-user.target
            """#
        for text in [fixture, fixture.replacingOccurrences(of: "\n", with: "\r\n")] {
            let lines = EditorLineIndex(text), source = text as NSString
            let syntax = TextSyntax.color(text, language: .systemdUnit)
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "systemd-unit-lexing") }
            let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .systemdUnit, lines: lines, cancelled: { false })
            try need(outline.availability == .ready
                && outline.entries.map(\.title) == ["Unit", "Description", "Service", "Environment", "RestartSec", "Install", "WantedBy"]
                && outline.entries.filter { $0.kind == .heading }.map(\.line) == [1, 4, 10],
                "systemd-unit-directives-and-continuation")
            try need(tokens.filter { $0.kind == .comment }.count == 2
                && tokens.contains { $0.kind == .string && source.substring(with: $0.range) == "[Not a section]" },
                "systemd-unit-comments-within-continuation")
            let folds = EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: text)
            try need(Set(folds.byLine.keys) == [1, 4, 10], "systemd-unit-section-folds")
        }
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "generated@.service") == .systemdUnit
            && EditorOpeningSupport.syntax(forFilename: "generated.TIMER") == .systemdUnit
            && EditorOpeningSupport.syntax(forFilename: "unrelated.conf") != .systemdUnit
            && TextSyntaxLanguage.systemdUnit.lineCommentStyle == .hash, "systemd-unit-file-support")
        let related = #"""
            [Unit]
            After=network-online.target \
            ; comment between continued parts
                example@instance.service
            Requires=time-sync.target
            Wants=
            Requires=%i.service plain.target
            Before=timer.target \

            [Service]
            After=wrong-section.service
            Environment=BACKSLASH=one\\
            [Install]
            WantedBy=multi-user.target
            Also=helper@.service
            """#
        for text in [related, "\u{feff}" + related.replacingOccurrences(of: "\n", with: "\r\n")] {
            guard let report = try EditorSystemdUnitRelationships.read(text) else { throw Failure(stage: "systemd-relationships-report") }
            let source = text as NSString
            try need(report.entries.map(\.unit) == ["network-online.target", "example@instance.service", "time-sync.target",
                nil, "timer.target", "multi-user.target", "helper@.service"] && report.entries.map(\.line) == [2, 4, 5, 6, 8, 14, 15]
                && report.entries.map(\.directive.group) == [.ordering, .ordering, .requirement, .requirement, .ordering, .installation, .installation]
                && report.hasOmissions, "systemd-relationship-assignments")
            try need(report.entries.allSatisfy { entry in
                let written = entry.unit ?? "Wants="
                return source.substring(with: .init(location: entry.offset, length: written.utf16.count)) == written
            }, "systemd-relationship-source-offsets")
            let sheet = NativeTextEditorWindow.makeSystemdRelationshipsChoice(report)
            guard let view = sheet.contentForVerification else { throw Failure(stage: "systemd-relationships-sheet") }
            let sheetTitles = UIVerification.viewTree(from: view).compactMap { ($0 as? NSButton)?.title }
            try need(sheetTitles.contains("Go to Source"), "systemd-relationship-native-source-control")
        }
        let syntax = TextSyntax.color(related, language: .systemdUnit)
        let outline = EditorDocumentOutline.prepare(text: related, syntax: syntax, language: .systemdUnit,
            lines: EditorLineIndex(related), cancelled: { false })
        try need(outline.entries.filter { $0.kind == .heading }.map(\.title) == ["Unit", "Service", "Install"],
            "systemd-blank-and-even-backslash-end-continuation")
        let large = "[Unit]\n" + String(repeating: "After=one.service\n", count: 260)
        let bounded = try EditorSystemdUnitRelationships.read(large)
        try need(bounded?.entries.count == 256 && bounded?.hasOmissions == true, "systemd-relationships-bounded")
    }

    private static func verifyDesktopEntrySyntaxModel() throws {
        let fixture = """
            # Generated launcher
            [Desktop Entry]
            Type=Application
            Name=Café ☕
            Name[sr_RS@latin] = Primer
            Exec=/usr/bin/generated --search=%u # literal
            Categories=Utility;Graphics;
            Terminal=false
            [Desktop Action Inspect]
            Name=Inspect
            Exec=/usr/bin/generated --inspect
            """
        func prepare(_ text: String) -> EditorDocumentOutline {
            EditorDocumentOutline.prepare(text: text, syntax: TextSyntax.color(text, language: .desktopEntry),
                language: .desktopEntry, lines: EditorLineIndex(text), cancelled: { false })
        }
        for text in [fixture, fixture.replacingOccurrences(of: "\n", with: "\r\n")] {
            let lines = EditorLineIndex(text), source = text as NSString
            let outline = prepare(text)
            try need(outline.availability == .ready && outline.diagnostic == nil
                && outline.entries.map(\.title) == ["Desktop Entry", "Type", "Name", "Name[sr_RS@latin]",
                    "Exec", "Categories", "Terminal", "Desktop Action Inspect", "Name", "Exec"]
                && outline.entries[3].offset == source.range(of: "Name[sr_RS@latin]").location,
                "desktop-entry-outline-with-localized-keys")
            let folds = EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: text)
            try need(Set(folds.byLine.keys) == [2, 9], "desktop-entry-folds")
            guard case .tokens(let tokens) = TextSyntax.color(text, language: .desktopEntry) else {
                throw Failure(stage: "desktop-entry-lexing")
            }
            try need(tokens.filter { $0.kind == .comment }.count == 1
                && tokens.contains { $0.kind == .string && source.substring(with: $0.range) == "Utility;Graphics;" }
                && tokens.contains { $0.kind == .string && source.substring(with: $0.range).hasSuffix("# literal") },
                "desktop-entry-values-and-comments")
        }
        try need(prepare("[Desktop Entry]\nName=A\nNAME=B").diagnostic == nil
            && prepare("[Desktop Entry]\nName=A\n  Name=B").diagnostic?.column == 3
            && prepare("[Desktop Entry]\nName=A\n[Desktop Entry]").diagnostic?.line == 3
            && prepare("[Desktop Action Inspect]\nName=A").diagnostic?.line == 1
            && prepare("[Desktop Entry]\n; not a comment").diagnostic?.line == 2
            && prepare("[Desktop Entry]\nName[]=A").diagnostic?.line == 2,
            "desktop-entry-structure-diagnostics")
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "generated.desktop") == .desktopEntry
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "generated.directory") == .desktopEntry
            && TextSyntaxLanguage.desktopEntry.lineCommentStyle == .hash,
            "desktop-entry-opening-support")
    }

    private static func verifyDockerStageModel() throws {
        let draft = ["# escape=`", "# 🧭 Generated stage references", "FROM alpine AS `", "    Builder",
            "FROM BuIlDeR AS final", "COPY --link --from=builder /name /name", "COPY --from=0 /number /number",
            "RUN <<SCRIPT", "FROM ignored AS builder", "COPY --from=builder /hidden /hidden", "SCRIPT",
            "COPY --from=registry.example/base:1 /outside /outside", "COPY --from=final /self /self",
            "COPY --from=builder --from=0 /ambiguous /ambiguous", "# COPY --from=builder /comment /comment",
            "COPY --from=$STAGE /variable /variable", "COPY --from=next /future /future", "FROM sleep AS next"].joined(separator: "\n")
        let source = draft as NSString
        let expected = source.range(of: "FROM alpine").location
        func result(line marker: String, selecting word: String, in text: String = draft) throws -> EditorDraftReferenceResult {
            let nested = marker as NSString, range = (text as NSString).range(of: marker), part = nested.range(of: word)
            try need(range.location != NSNotFound && part.location != NSNotFound, "docker-stage-fixture")
            return EditorBuildSyntax.dockerStage(in: text, at: range.location + part.location + 1, cancelled: { false })
        }
        for (marker, word) in [("FROM BuIlDeR AS final", "BuIlDeR"), ("COPY --link --from=builder /name", "builder"),
                               ("COPY --from=0 /number", "0")] {
            guard case .matches(_, let rows, false) = try result(line: marker, selecting: word) else {
                throw Failure(stage: "docker-stage-exact-target")
            }
            try need(rows.count == 1 && rows[0].offset == expected && rows[0].line == 3, "docker-stage-UTF16-and-continued-header")
        }
        for (marker, word) in [("COPY --from=builder /hidden", "builder"), ("COPY --from=final /self", "final"),
                               ("# COPY --from=builder /comment", "builder"), ("COPY --from=$STAGE /variable", "$STAGE"),
                               ("COPY --from=builder --from=0", "builder"), ("COPY --from=registry.example/base:1 /outside", "registry"),
                               ("COPY --from=next /future", "next"), ("FROM ignored AS builder", "ignored")] {
            guard case .unavailable = try result(line: marker, selecting: word) else { throw Failure(stage: "docker-stage-unbound-reference") }
        }
        let duplicated = draft + "\nFROM scratch AS BUILDER\n"
        guard case .unavailable = try result(line: "COPY --link --from=builder /name", selecting: "builder", in: duplicated),
              case .unavailable = EditorBuildSyntax.dockerStage(in: draft, at: expected, cancelled: { true }) else {
            throw Failure(stage: "docker-stage-ambiguity-or-cancel")
        }
        let continued = draft + "\nCOPY --link \u{0060}\n    --from=Builder /continued /result"
            + "\nCOPY --from=Builder \u{0060}\n    --from=0 /duplicate /result"
            + "\nRUN --mount=type=bind,from=Builder,target=/input --mount=target=/opt,from=builder echo generated"
            + "\nRUN --mount=type=cache,from=Builder,target=/cache echo generated"
            + "\nRUN --mount=type=bind,from=Builder,from=final,target=/ambiguous echo generated"
            + "\nRUN echo --mount=type=bind,from=Builder,target=/shell"
            + "\n" + #"RUN --mount=type=bind,source="/a,from=Builder",target=/quoted echo generated"#
        let continuedSource = continued as NSString
        let alias = source.range(of: "    Builder").location + 4
        let caret = continuedSource.range(of: "    --from=Builder /continued").location + "    --from=".utf16.count
        guard case .matches("Builder", let uses, false) = EditorBuildSyntax.dockerStage(in: continued, at: alias,
            toward: .references, cancelled: { false }),
              case .matches(_, let target, false) = EditorBuildSyntax.dockerStage(in: continued, at: caret, cancelled: { false }),
              case .matches("Builder", let numericUses, false) = EditorBuildSyntax.dockerStage(
                in: continued, at: NSMaxRange(source.range(of: "COPY --from=")), toward: .references, cancelled: { false }),
              case .unavailable = EditorBuildSyntax.dockerStage(in: duplicated, at: alias, toward: .references, cancelled: { false })
        else { throw Failure(stage: "docker-stage-reference-resolution") }
        let mount = NSMaxRange(continuedSource.range(of: "--mount=type=bind,from="))
        let defaultMount = NSMaxRange(continuedSource.range(of: "--mount=target=/opt,from="))
        guard case .matches(_, let mountTarget, false) = EditorBuildSyntax.dockerStage(in: continued, at: mount, cancelled: { false }),
              mountTarget.map(\.offset) == [expected] else { throw Failure(stage: "docker-bind-mount-exact-target") }
        let expectedUses = [source.range(of: "FROM BuIlDeR").location + 5,
            NSMaxRange(source.range(of: "COPY --link --from=")),
            NSMaxRange(source.range(of: "COPY --from=")), caret, mount, defaultMount]
        try need(uses.map(\.offset) == expectedUses && uses == numericUses && target.map(\.offset) == [expected],
            "docker-stage-literal-references-and-continued-copy-positions")
        let longCopy = draft + "\nCOPY --from=builder /" + String(repeating: "x", count: 3_000) + " /destination"
        let knownUse = NSMaxRange((longCopy as NSString).range(of: "COPY --from=", options: .backwards))
        guard case .matches(_, let found, false) = EditorBuildSyntax.dockerStage(in: longCopy, at: knownUse, cancelled: { false }),
              found.map(\.offset) == [expected] else { throw Failure(stage: "docker-stage-long-copy-reference") }
        let outline = EditorBuildSyntax.prepare(draft, language: .dockerfile, lines: .init(draft), cancelled: { false }).1
        try need(outline.entries.map(\.title) == ["Builder", "final", "next"], "docker-stage-outline-remains-exact")
    }

    private static func verifyGraphQLFragmentsModel() throws {
        let draft = """
            # Notes about 🧭 and ...Profile
            query Directory {
              users {
                ...Profile
                ... on Account { id }
                ... @include(if: true) { name }
                detail(input: {label: "...Profile"}) { id }
              }
            }
            fragment Profile on Account {
              id
            }
            fragment Consumer on Account {
              ... # A spread may span more than one line
                Profile
            }
            type Profile {
              id: ID
            }
            """.replacingOccurrences(of: "\n", with: "\r\n")
        let source = draft as NSString
        let declaration = source.range(of: "fragment Profile").location + "fragment ".utf16.count
        let firstSpread = source.range(of: "    ...Profile").location + 4
        let secondName = source.range(of: "    Profile\r\n").location + 4
        let lines = EditorLineIndex(draft)
        guard case .matches("Profile", let chosen, false) = EditorGraphQLSyntax.findFragment(in: draft, at: firstSpread,
            toward: .target, cancelled: { false }),
            case .matches("Profile", let uses, false) = EditorGraphQLSyntax.findFragment(in: draft, at: declaration,
                toward: .references, cancelled: { false }) else { throw Failure(stage: "graphql-named-fragment") }
        try need(chosen.count == 1 && chosen.first?.offset == declaration && chosen.first?.line == lines.location(at: declaration)?.line,
            "graphql-exact-declaration")
        try need(uses.map(\.offset) == [firstSpread + 3, secondName], "graphql-exact-spreads")
        for ignored in ["# Notes about 🧭 and ...Profile", "... on Account", "... @include", "\"...Profile\"", "type Profile"] {
            let range = source.range(of: ignored)
            try need(range.location != NSNotFound, "graphql-refusal-fixture")
            guard case .unavailable = EditorGraphQLSyntax.findFragment(in: draft, at: NSMaxRange(range) - 1,
                toward: .target, cancelled: { false }) else { throw Failure(stage: "graphql-ignored-lexical-context") }
        }

        let anonymous = "{ ...Profile }\nfragment Profile on Account { id }"
        guard case .matches("Profile", let fromAnonymous, false) = EditorGraphQLSyntax.findFragment(in: anonymous, at: 2,
            toward: .target, cancelled: { false }), fromAnonymous.first?.line == 2 else { throw Failure(stage: "graphql-anonymous-operation") }
        let duplicate = draft + "\r\nfragment Profile on Account { name }"
        for refused in [duplicate, draft + "\nquery Extra {", draft.replacingOccurrences(of: "fragment Profile", with: "fragment PROFILE")] {
            guard case .unavailable = EditorGraphQLSyntax.findFragment(in: refused, at: firstSpread, toward: .target, cancelled: { false })
            else { throw Failure(stage: "graphql-ambiguous-malformed-or-case") }
        }
        guard case .unavailable = EditorGraphQLSyntax.findFragment(in: draft, at: firstSpread, toward: .target, cancelled: { true })
        else { throw Failure(stage: "graphql-cancel") }
        let repeated = "query Many {\n" + String(repeating: "  ...Profile\n", count: 132) + "}\nfragment Profile on Account { id }"
        let definition = (repeated as NSString).range(of: "fragment Profile").location + "fragment ".utf16.count
        guard case .matches("Profile", let limited, true) = EditorGraphQLSyntax.findFragment(in: repeated, at: definition,
            toward: .references, cancelled: { false }), limited.count == 128 else { throw Failure(stage: "graphql-choice-limit") }
    }

    private static func verifySQLCTENavigationModel() throws {
        let draft = ["-- 🧭 Generated statement",
            "WITH RECURSIVE Seeds(n) AS (VALUES (1)),",
            "  Chain(n) AS NOT MATERIALIZED (SELECT n FROM SeEDs UNION ALL SELECT n+1 FROM chain WHERE n<4),",
            "  \"Visible Results\" AS MATERIALIZED (SELECT * FROM chain)",
            "SELECT 'FROM seeds' FROM \"Visible Results\" INNER JOIN seeds ON true;",
            "SELECT * FROM seeds;"].joined(separator: "\n")
        func target(_ marker: String, selecting word: String, in text: String = draft) throws -> EditorDraftReferenceResult {
            let phrase = (text as NSString).range(of: marker), name = (marker as NSString).range(of: word)
            try need(phrase.location != NSNotFound && name.location != NSNotFound, "sql-cte-fixture")
            return EditorSQLCTENavigation.declaration(in: text, at: phrase.location + name.location + 1, cancelled: { false })
        }
        let source = draft as NSString
        for (marker, word, declared, line) in [("FROM SeEDs UNION", "SeEDs", "Seeds(n)", 2),
                ("FROM chain WHERE", "chain", "Chain(n)", 3), ("FROM \"Visible Results\" INNER", "Visible Results", "\"Visible Results\" AS", 4),
                ("JOIN seeds ON", "seeds", "Seeds(n)", 2)] {
            guard case .matches(_, let rows, false) = try target(marker, selecting: word) else { throw Failure(stage: "sql-cte-target") }
            try need(rows.count == 1 && rows[0].line == line && rows[0].offset == source.range(of: declared).location, "sql-cte-exact-offset")
        }
        let deletion = "-- Generated 🧭\nWITH seeds AS (SELECT 1)\nDELETE FROM seeds AS victim USING seeds AS input WHERE false;"
        let qualified = deletion.replacingOccurrences(of: "FROM seeds AS victim", with: "FROM archive.seeds AS victim")
        let nested = "WITH seeds AS (VALUES (1)), gone AS (DELETE FROM seeds USING seeds RETURNING 1) SELECT * FROM gone;"
        for text in [deletion, qualified, nested] {
            guard case .matches(_, let rows, false) = try target("USING seeds", selecting: "seeds", in: text) else {
                throw Failure(stage: "sql-cte-delete-using-target")
            }
            try need(rows.map(\.offset) == [(text as NSString).range(of: "seeds AS (").location],
                "SQL DELETE USING follows the exact CTE declaration")
        }
        for (marker, word, text) in [("'FROM seeds'", "seeds", draft), ("SELECT * FROM seeds;", "seeds", draft),
                ("FROM schema.seeds", "seeds", "WITH seeds AS (SELECT 1) SELECT * FROM schema.seeds;"),
                ("FROM seeds()", "seeds", "WITH seeds AS (SELECT 1) SELECT * FROM seeds();"),
                ("FROM seeds AS victim", "seeds", deletion), ("FROM seeds USING", "seeds", nested),
                ("USING seeds()", "seeds", deletion.replacingOccurrences(of: "USING seeds", with: "USING seeds()")),
                ("USING seeds", "seeds", deletion.replacingOccurrences(of: "FROM seeds AS victim", with: "FROM ONLY")),
                ("USING seeds", "seeds", "WITH seeds AS (SELECT 1) SELECT * FROM events JOIN history USING seeds;"),
                ("USING seeds", "seeds", "WITH seeds AS (DELETE FROM events) DELETE FROM history USING seeds;"),
                ("DISTINCT FROM seeds", "seeds", "WITH seeds AS (SELECT 1) SELECT 1 IS DISTINCT FROM seeds;"),
                ("FROM seeds)", "seeds", "WITH seeds AS (SELECT 1) SELECT EXTRACT(day FROM seeds);"),
                ("FROM later)", "later", "WITH first_item AS (SELECT * FROM later), later AS (SELECT 1) SELECT * FROM first_item;"),
                ("FROM seeds;", "seeds", "WITH seeds AS (SELECT 1), \"SEEDS\" AS (SELECT 2) SELECT * FROM seeds;"),
                ("FROM seeds;", "seeds", "WITH seeds(n,) AS (SELECT 1) SELECT * FROM seeds;"),
                ("FROM seeds;", "seeds", "WITH seeds AS (SELECT 1) SELECT [FROM copy] FROM seeds;"),
                ("$body$FROM seeds$body$", "seeds", "WITH seeds AS (SELECT 1) SELECT $body$FROM seeds$body$ FROM seeds;")] {
            guard case .unavailable = try target(marker, selecting: word, in: text) else { throw Failure(stage: "sql-cte-scope") }
        }
        guard case .unavailable = EditorSQLCTENavigation.declaration(in: draft, at: 0, cancelled: { true }),
              case .unavailable = EditorSQLCTENavigation.declaration(in: String(repeating: "a", count: 131_073), at: 1, cancelled: { false })
        else { throw Failure(stage: "sql-cte-limit") }
        let function = "CREATE FUNCTION sample() RETURNS int AS $body$BEGIN RETURN ';🧭'; END;$body$ LANGUAGE plpgsql;"
        let query = #"SELECT E'text\'; more', "quoted; name" FROM sample() /* outer /* ; */ inner */;"#
        let final = "SELECT ARRAY[1, 2]"
        let statements = "-- Header;\r\(function)\r\n\(query)\r\n\(final) -- trailing"
        guard case .statements(let found, false) = EditorSQLStatements.read(statements, cancelled: { false }) else {
            throw Failure(stage: "sql-statement-fixture")
        }
        try need(found.map { (statements as NSString).substring(with: $0.range) } == [function, query, final]
            && found.map(\.line) == [2, 3, 4], "sql-statement-boundaries")
        for invalid in ["SELECT 'open", "SELECT $x$ open;", "SELECT 1; /* /* */", "SELECT (1;", "COPY rows FROM STDIN;",
                        "SELECT 1\nGO\nSELECT 2;", "DELIMITER //", "BEGIN ATOMIC SELECT 1; END;", "SELECT 1 \\g",
                        "SET standard_conforming_strings = off;"] {
            guard case .unavailable = EditorSQLStatements.read(invalid, cancelled: { false }) else {
                throw Failure(stage: "sql-statement-ambiguity")
            }
        }
        guard case .statements(let limited, true) = EditorSQLStatements.read(String(repeating: "SELECT 1;\n", count: 129), cancelled: { false }),
              limited.count == 128 else { throw Failure(stage: "sql-statement-limit") }
    }

    private static func verifyHurlSyntaxModel() throws {
        let fixture = [
            "# Local request draft", "GET https://example.invalid/fixture", "[Query]", "name: {{ generated }}",
            "HTTP/2 204", "[Asserts]", "body == ```raw", "POST https://example.invalid/in-fence", "```",
            "GET {{ host }}/next # linked fixture", "<item key=\"one>two\">", "PUT https://example.invalid/in-xml",
            "<child/>", "</item>", "HTTP 200", "{", #"  "title": "Example }", "variables": [{{ value }}]"#, "}",
            "POST https://example.invalid/last", "file, generated.json;", "HTTP *", "[Captures]", "number: status",
        ]
        for newline in ["\n", "\r\n"] {
            let draft = fixture.joined(separator: newline)
            let lines = EditorLineIndex(draft)
            let (syntax, outline) = EditorHTTPRequestSyntax.prepare(draft, lines: lines, hurl: true, cancelled: { false })
            try need(outline.availability == .ready && outline.entries.map(\.title) == [
                "GET request", "Query", "HTTP/2 204 response", "Asserts", "GET request", "HTTP 200 response",
                "POST request", "HTTP * response", "Captures",
            ] && outline.entries.filter({ $0.depth == 0 }).map(\.line) == [2, 10, 19], "Hurl request and response outlines")
            let folds = EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: draft)
            try need(Set(folds.byLine.keys) == [2, 10, 19], "Hurl folds complete request entries")
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "Hurl syntax spans") }
            let source = draft as NSString
            let keywords = tokens.filter { $0.kind == .keyword }.map { source.substring(with: $0.range) }
            let placeholders = tokens.filter { $0.kind == .literal }.map { source.substring(with: $0.range) }
            try need(keywords == ["GET", "HTTP/2", "GET", "HTTP", "POST", "HTTP"]
                && placeholders == ["{{ generated }}", "{{ host }}", "{{ value }}"]
                && !outline.entries.contains(where: { $0.title.contains("example.invalid") }), "Hurl preserves UTF-16 ranges and hides request URLs in navigation")
            try need(TextSyntax.color(draft, language: .hurl) == syntax
                && EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .hurl, lines: lines, cancelled: { false }) == outline,
                "Hurl highlighting follows the normal editor preparation")
        }
        try need(EditorOpeningSupport.syntax(forFilename: "Requests.HURL") == .hurl
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "requests.hurl") == nil, "Hurl source is available through explicit editing")
        let partial = fixture.prefix(8).joined(separator: "\n")
        try need(EditorHTTPRequestSyntax.prepare(partial, lines: .init(partial), hurl: true, cancelled: { false })
            .1.entries.filter({ $0.depth == 0 }).count == 1, "An incomplete Hurl body does not invent request entries")
        try need(EditorHTTPRequestSyntax.prepare(partial, lines: .init(partial), hurl: true, cancelled: { true }).0 == .plain(.cancelled),
            "Hurl parsing respects a retired editor request")
    }

    private static func verifyHTTPRequestSyntaxModel() throws {
        let fixture = [
            "@baseUrl = https://example.invalid",
            "### List generated files",
            "PROPFIND {{ baseUrl }}/files HTTP/1.1",
            "Depth: 1",
            "Authorization: Bearer {{ token }}",
            "",
            "< ./generated-input.xml",
            "> {%",
            "### This is inert script source",
            "GET https://example.invalid/inert",
            "%}",
            "###",
            "# @name = Read generated file",
            "https://example.invalid/files?key=generated-private-text",
            "",
            "GET /body-not-a-request",
            "###",
            "GET /relative"
        ]
        for ending in ["\n", "\r\n"] {
            let text = fixture.joined(separator: ending)
            let lines = EditorLineIndex(text)
            let (syntax, outline) = EditorHTTPRequestSyntax.prepare(text, lines: lines, cancelled: { false })
            try need(outline.entries.map(\.title) == ["List generated files", "Read generated file", "GET request"]
                && outline.entries.map(\.line) == [3, 14, 18], "http-request-inert-names-and-outline")
            let folds = EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: text)
            try need(Set(folds.byLine.keys) == [3, 14], "http-request-block-folding")
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "http-request-lexing") }
            let source = text as NSString
            func spellings(_ kind: TextSyntaxToken.Kind) -> [String] {
                tokens.filter { $0.kind == kind }.map { source.substring(with: $0.range) }
            }
            try need(spellings(.keyword) == ["PROPFIND", "GET"]
                && spellings(.property) == ["@baseUrl", "Depth", "Authorization"]
                && spellings(.literal) == ["{{ baseUrl }}", "HTTP/1.1", "{{ token }}"],
                "http-request-lf-crlf-utf16-ranges")
            let routed = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .httpRequest,
                lines: lines, cancelled: { false })
            try need(routed == outline && TextSyntax.color(text, language: .httpRequest) == syntax, "http-request-editor-route")
        }
        try need(EditorOpeningSupport.syntax(forFilename: "requests.HTTP") == .httpRequest
            && EditorOpeningSupport.syntax(forFilename: "requests.rest") == .httpRequest
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "requests.http") == nil,
            "http-request-explicit-opening")
        let cancelled = EditorHTTPRequestSyntax.prepare(fixture.joined(separator: "\n"),
            lines: EditorLineIndex(fixture.joined(separator: "\n")), cancelled: { true })
        try need(cancelled.0 == .plain(.cancelled) && cancelled.1.entries.isEmpty, "http-request-cancelled")

        let variableFixture = [
            "@host = generated-value-one", "@port = 443", "# @host = comment",
            "GET https://{{ host }}:{{port}}/🧭 HTTP/1.1 > {%", "const value = '{{host}}'", "%}",
            "X-Host: {{host}}", "X-Nested: {{host.path}}", "X-Dynamic: {{$host}}", "X-Case: {{Host}}", "",
            "{\"host\":\"{{host}}\"}", "###", "@host = generated-value-two", "GET https://{{host}}/second"
        ]
        for ending in ["\n", "\r\n"] {
            let text = variableFixture.joined(separator: ending)
            let source = text as NSString
            func navigate(_ spelling: String, _ direction: EditorDraftReferenceDirection) -> EditorDraftReferenceResult {
                EditorHTTPRequestSyntax.findVariable(in: text, at: source.range(of: spelling).location, toward: direction, cancelled: { false })
            }
            guard case .matches(let name, let declarations, false) = navigate("{{ host }}", .target),
                  case .matches(let referenceName, let references, false) = navigate("@host", .references) else {
                throw Failure(stage: "http-variable-navigation")
            }
            try need(name == "host" && declarations.map(\.line) == [1, 14] && declarations.allSatisfy { $0.excerpt == "@host" }
                && referenceName == name && references.map(\.line) == [4, 7, 12, 15] && references.allSatisfy { $0.excerpt == "{{host}}" },
                "http-variable-exact-draft-locations-without-values")
            for excluded in ["{{host.path}}", "{{$host}}", "{{Host}}", "const value"] {
                guard case .unavailable = navigate(excluded, .target) else { throw Failure(stage: "http-variable-unsupported-source") }
            }
        }
        let many = "@host = generated\nGET https://{{host}}/\n\n" + String(repeating: "{{host}}\n", count: 132)
        guard case .matches(_, let limited, true) = EditorHTTPRequestSyntax.findVariable(in: many, at: 0, toward: .references, cancelled: { false }),
              limited.count == EditorDraftReferenceResult.maximumMatches else { throw Failure(stage: "http-variable-reference-limit") }
    }

    private static func verifyJavaPropertiesModel() throws {
        let records = [
            #"! Comment ignores \u12ZZ\"#,
            #"spaced\ key : a \u00\"#,
            #"  41 \\"#,
            #"section\"#,
            #"   .next=first\"#,
            #"  # continued value, not a comment"#,
            #"literal=\\uZZZZ"#,
            #"=empty key"#,
            #"last=👀"#
        ]
        func prepare(_ text: String) -> EditorDocumentOutline {
            EditorDocumentOutline.prepare(text: text, syntax: TextSyntax.color(text, language: .javaProperties),
                language: .javaProperties, lines: .init(text), cancelled: { false })
        }
        for separator in ["\n", "\r\n"] {
            let text = records.joined(separator: separator), source = text as NSString, lines = EditorLineIndex(text)
            let outline = prepare(text)
            try need(outline.availability == .ready && outline.diagnostic == nil
                && outline.entries.map(\.line) == [2, 4, 7, 8, 9]
                && outline.entries.map(\.offset) == [#"spaced\ key"#, "section", "literal=", "=empty", "last="]
                    .map { source.range(of: $0).location }
                && outline.entries.map(\.title) == [#"spaced\ key"#, #"section\↵   .next"#, "literal", "Empty key", "last"],
                "java-properties-escaped-key-values-and-continuations")
            let folds = EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: text)
            try need(Set(folds.byLine.keys) == [2, 4] && folds.byLine[4].map {
                NSMaxRange($0.hidden) == source.range(of: "literal=").location
            } == true, "java-properties-fold-hides-continued-lines-only")
            let broken = text.replacingOccurrences(of: "41 ", with: "z1 ")
            let checked = prepare(broken)
            let offset = (broken as NSString).range(of: #"\u00"#).location
            try need(checked.diagnostic?.offset == offset && checked.diagnostic?.line == 2,
                "java-properties-invalid-continued-unicode-escape")
            guard case .document(let blocks) = EditorDocumentPreview.prepare(broken, format: .javaProperties,
                outline: checked, cancelled: { false }) else { throw Failure(stage: "java-properties-structure-preview") }
            try need(blocks.last?.sourceLine == 2 && blocks.last?.sourceOffset == offset,
                "java-properties-preview-issue-jumps-to-authored-escape")
        }
        try need(prepare(#"p\u12=x"#).diagnostic?.offset == 1 && prepare(#"p=\q"#).diagnostic == nil
            && prepare(#"p=\uu0001"#).diagnostic?.offset == 2 && EditorOpeningSupport.syntax(forFilename: "build.properties") == .javaProperties,
            "java-properties-escape-specific-errors")
        let many = String(repeating: "name=value\n", count: EditorDocumentOutline.maximumEntries + 1)
        try need(prepare(many).availability == .limited && prepare(many).entries.count == EditorDocumentOutline.maximumEntries,
            "java-properties-outline-bound")
    }

    private static func verifyGitConfigSyntaxModel() throws {
        let fixture = #"""
            # Generated config
            [core] filemode
                bare-worktree
                notes = "a#;z" ; trailing comment
                description = "first\
            [continued-data] #; inside quotes" # another comment
            [submodule "Café \"Fixture]"]
                path = Fixture
                url = ../Generated
            [section.Legacy]
                value = true
                value = false
            [includeIf "gitdir:~/Generated/"]
                path = "unopened.inc"
            """#
        func prepare(_ text: String) -> (TextSyntaxResult, EditorDocumentOutline) {
            EditorGitConfigSyntax.prepare(text, lines: EditorLineIndex(text), cancelled: { false })
        }
        for text in [fixture, fixture.replacingOccurrences(of: "\n", with: "\r\n")] {
            let lines = EditorLineIndex(text), source = text as NSString
            let (syntax, outline) = prepare(text)
            try need(outline.availability == .ready && outline.diagnostic == nil
                && outline.entries.map(\.title) == ["core", "filemode", "bare-worktree", "notes", "description",
                    #"submodule "Café \"Fixture]""#, "path", "url", "section.Legacy", "value", "value",
                    #"includeIf "gitdir:~/Generated/""#, "path"], "git-config-quoted-sections-and-multivars")
            try need(outline.entries[5].offset == source.range(of: "[submodule").location
                && outline.entries[1].line == 2 && outline.entries[1].depth == 1 && outline.entries.last?.line == 14,
                "git-config-utf16-offsets-and-same-line-setting")
            let folds = EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: text)
            try need(Set(folds.byLine.keys) == [2, 7, 10, 13], "git-config-section-folds")
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "git-config-lexing") }
            try need(tokens.filter { $0.kind == .comment }.count == 3
                && tokens.filter { $0.kind == .literal }.count == 2
                && tokens.contains { $0.kind == .string && source.substring(with: $0.range) == #""a#;z""# }
                && tokens.contains { $0.kind == .string && source.substring(with: $0.range).hasPrefix("[continued-data]") },
                "git-config-continuations-values-and-comments")
            let routed = EditorDocumentOutline.prepare(text: text, syntax: TextSyntax.color(text, language: .gitConfig),
                language: .gitConfig, lines: lines, cancelled: { false })
            try need(routed == outline, "git-config-normal-analysis-route")
        }
        try need(prepare("path = value").1.diagnostic?.line == 1
            && prepare("[core]\nvalue: one").1.diagnostic?.column == 6
            && prepare("[core]\nflag # comment").1.diagnostic?.line == 2
            && prepare("[core]\nvalue = \\").1.diagnostic == nil
            && prepare("[core]\nvalue = \"unfinished").1.diagnostic?.line == 2
            && prepare("[core]\nvalue = \\z").1.diagnostic?.column == 9
            && prepare("[section \"no close]\ntrue").1.diagnostic?.line == 1,
            "git-config-structural-diagnostics")
        try need(EditorOpeningSupport.syntax(forFilename: ".gitconfig") == .gitConfig
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: ".gitconfig") == nil
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: ".gitmodules") == .gitConfig
            && EditorOpeningSupport.syntax(forFilename: ".gitattributes") == .gitAttributes
            && TextSyntaxLanguage.gitConfig.lineCommentStyle == .hash, "git-config-distinct-opening-policy")
    }

    private static func verifyDotEnvSyntaxModel() throws {
        let rows = [
            "# Generated 🧭", "  export SERVICE_MODE = \"sample # literal\" # comment",
            "BLOCK='starting", "NOT_A_DECLARATION=hidden-in-value", "still in the value", "end' # complete",
            "EMPTY=", "export = literal name", "2INVALID=ignored", "TRAIL=first # remaining", "RUN=$(inert)",
            "OPEN=\"unfinished", "ALSO_HIDDEN=generated",
        ]
        for separator in ["\n", "\r\n"] {
            let text = rows.joined(separator: separator)
            let lines = EditorLineIndex(text)
            let (syntax, outline) = EditorDotEnvSyntax.prepare(text, lines: lines, cancelled: { false })
            let expected = ["SERVICE_MODE", "BLOCK", "EMPTY", "export", "TRAIL", "RUN", "OPEN"]
            try need(outline.entries.map(\.title) == expected && outline.entries.map(\.line) == [2, 3, 7, 8, 10, 11, 12]
                && outline.entries.allSatisfy { $0.valueRange == nil }, "dotenv-names-without-values")
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "dotenv-token-shape") }
            let encoded = text as NSString
            try need(tokens.contains { $0.kind == .string && encoded.substring(with: $0.range) == "\"sample # literal\"" }
                && tokens.contains { $0.kind == .comment && encoded.substring(with: $0.range) == "# complete" }
                && tokens.contains { $0.kind == .string && encoded.substring(with: $0.range) == "$(inert)" },
                "dotenv-quoted-hash-and-literal-value")
            let folds = EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: text)
            try need(Set(folds.byLine.keys) == [3], "dotenv-check-multiline-fold")
            try need(TextSyntax.color(text, language: .dotenv) == syntax, "dotenv-syntax-route")
        }
        for name in [".env", ".env.example", ".ENV.Staging", "Service.env"] {
            try need(EditorOpeningSupport.syntax(forFilename: name) == .dotenv
                && EditorOpeningSupport.inlineSourceLanguage(forFilename: name) == nil
                && AutomaticMetadataPolicy.excludesProjectText(URL(fileURLWithPath: "/generated/" + name)),
                "dotenv-explicit-buffer-only")
        }
        let large = (0...EditorDocumentOutline.maximumEntries).map { "VARIABLE_\($0)=generated" }.joined(separator: "\n")
        let limited = EditorDotEnvSyntax.prepare(large, lines: .init(large), cancelled: { false }).1
        try need(limited.availability == .limited && limited.entries.count == EditorDocumentOutline.maximumEntries,
            "dotenv-outline-budget")
        let cancelled = EditorDotEnvSyntax.prepare("CHECK=generated", lines: .init("CHECK=generated"), cancelled: { true })
        try need(cancelled.0 == .plain(.cancelled) && cancelled.1.entries.isEmpty, "dotenv-cancelled")
    }

    private static func verifyDotEnvReferenceModel() throws {
        let rows = [
            "# Generated 🧭", "  export MODE = synthetic-value", #"TEXT=prefix-${MODE}-suffix"#,
            #"DOUBLE="synthetic ${MODE} then ${mode}""#, #"QUOTED='do\'nt ${MODE}'"#,
            #"ESCAPED=\${MODE} $${MODE}"#, #"DEFAULT=${MISSING:-${MODE}}"#,
            #"COMMENTS=text # ${MODE}"#, #"COMMAND=$(inert ${MODE})"#, "BLOCK=\"start",
            #"HIDDEN=${MODE}"#, "end\"", #"NO_DECLARATION=${UNSET}"#,
        ]
        for newline in ["\n", "\r\n"] {
            let draft = rows.joined(separator: newline), lines = EditorLineIndex(draft), source = draft as NSString
            func find(_ line: Int, name: String = "MODE", direction: EditorDraftReferenceDirection = .target) throws -> EditorDraftReferenceResult {
                guard let range = lines.contentRange(at: line - 1) else { throw Failure(stage: "dotenv-reference-line") }
                let selected = source.range(of: name, options: .backwards, range: range)
                guard selected.location != NSNotFound else { throw Failure(stage: "dotenv-reference-marker") }
                return EditorDotEnvSyntax.find(in: draft, at: selected.location, toward: direction, cancelled: { false })
            }
            guard case .matches("MODE", let target, false) = try find(3), target.count == 1,
                  target.first?.line == 2, target.first?.excerpt == "MODE",
                  case .matches("MODE", let references, false) = try find(2, direction: .references),
                  references.map(\.line) == [3, 4], references.allSatisfy({ $0.excerpt == "${MODE}" }),
                  references.allSatisfy({ source.substring(with: .init(location: $0.offset, length: 4)) == "MODE" })
            else { throw Failure(stage: "dotenv-direct-reference-names-and-offsets") }
            for line in [5, 6, 7, 8, 9, 11] {
                guard case .unavailable = try find(line) else { throw Failure(stage: "dotenv-skips-opaque-values") }
            }
            try need(try find(4, name: "mode") == .unavailable("This variable has no declaration in the draft.")
                && find(13, name: "UNSET") == .unavailable("This variable has no declaration in the draft."), "dotenv-exact-name-only")
            let selected = source.range(of: "${MODE}").location + 2
            let duplicate = draft + newline + "MODE=second-generation"
            try need(EditorDotEnvSyntax.find(in: duplicate, at: selected, toward: .target, cancelled: { false })
                == .unavailable("This variable has more than one declaration in the draft."), "dotenv-ambiguous-declaration")
            let unfinished = draft + newline + "UNFINISHED=\"missing quote"
            guard case .unavailable = EditorDotEnvSyntax.find(in: unfinished, at: selected, toward: .target, cancelled: { false }),
                  case .unavailable = EditorDotEnvSyntax.find(in: draft, at: selected, toward: .target, cancelled: { true })
            else { throw Failure(stage: "dotenv-refuses-incomplete-or-cancelled-scan") }
        }
        let many = "VAR=example\nBODY=" + Array(repeating: "${VAR}", count: EditorDraftReferenceResult.maximumMatches + 1).joined(separator: "-")
        guard case .matches("VAR", let retained, true) = EditorDotEnvSyntax.find(in: many, at: 1, toward: .references, cancelled: { false }),
              retained.count == EditorDraftReferenceResult.maximumMatches else { throw Failure(stage: "dotenv-reference-menu-cap") }
    }

    private static func verifyMakefileNavigationModel() throws {
        let rows = [
            "# Generated 🧭", ".PHONY: build", "all check &: " + "\\",
            "  build | build-dir # build",
            "build: $(SOURCES) | build-dir", "\t@echo build",
            "install: build ; @echo build", "build-dir:",
            "target: NAME = build", "static: %.o: build",
            "pattern%: build", "computed: build$(SUFFIX)", "escape: build\\ target",
            "define opaque", "included: build", "endef", ".RECIPEPREFIX := >", ">echo build",
            "consumer: missing", "include other.mk",
        ]
        for newline in ["\n", "\r\n"] {
            let draft = rows.joined(separator: newline), lines = EditorLineIndex(draft), source = draft as NSString
            func find(_ index: Int, _ name: String = "build", _ direction: EditorDraftReferenceDirection = .target) throws
                -> EditorDraftReferenceResult {
                guard let line = lines.contentRange(at: index - 1) else { throw Failure(stage: "makefile-reference-line") }
                let range = source.range(of: name, options: .literal, range: line)
                guard range.location != NSNotFound else { throw Failure(stage: "makefile-reference-spelling") }
                return EditorMakefileNavigation.find(in: draft, at: range.location, toward: direction, cancelled: { false })
            }
            guard case .matches("build", let definitions, false) = try find(4),
                  definitions.map(\.line) == [5],
                  case .matches("build", let mentions, false) = try find(5, "build", .references),
                  mentions.map(\.line) == [4, 7],
                  case .matches("build-dir", let orderOnly, false) = try find(8, "build-dir", .references),
                  orderOnly.map(\.line) == [4, 5],
                  mentions.allSatisfy({ source.substring(with: .init(location: $0.offset, length: 5)) == "build" })
            else { throw Failure(stage: "makefile-exact-multiple-and-order-only-uses") }
            for line in [2, 6, 9, 10, 11, 12, 13, 15, 18] {
                guard case .unavailable = try find(line) else { throw Failure(stage: "makefile-opaque-or-non-rule-text") }
            }
            guard case .unavailable = try find(19, "missing") else { throw Failure(stage: "makefile-no-local-definition") }
            let caret = source.range(of: "install: build", options: .literal).location + "install: ".utf16.count
            let multiple = draft + newline + "build:: other"
            guard case .matches("build", let alternatives, false) = EditorMakefileNavigation.find(in: multiple, at: caret,
                toward: .target, cancelled: { false }), alternatives.map(\.line) == [5, rows.count + 1],
                case .unavailable = EditorMakefileNavigation.find(in: draft, at: caret, toward: .target, cancelled: { true })
            else { throw Failure(stage: "makefile-repeated-targets-and-cancellation") }
        }
        let bounded = "build:\n" + (0...EditorDraftReferenceResult.maximumMatches).map { "task\($0): build" }.joined(separator: "\n")
        guard case .matches("build", let list, true) = EditorMakefileNavigation.find(in: bounded, at: 0,
            toward: .references, cancelled: { false }), list.count == EditorDraftReferenceResult.maximumMatches
        else { throw Failure(stage: "makefile-dependent-result-cap") }
    }

    private static func verifyProtobufReferenceModel() throws {
        let rows = [
            "syntax = 'proto3';", "package work.sample;", "// Fake text 🔎 Type", "message Type {}",
            "enum State { UNKNOWN = 0; }", "message Container {", "  message Type {}",
            "  Type local_type = 1;", "  repeated .work.sample.Type global_type = 2;",
            "  oneof data { Type choice = 3; State state = 4; }",
            "  map<string, Type> by_name = 5 [(custom) = { type_name: 'Type fake = 6;' }];",
            "  .work /* opaque */ .sample.Type spaced = 7;", "}",
            "service Read {", "  rpc Call (stream Container.Type) returns (.work.sample.Type);", "}",
        ]
        for newline in ["\n", "\r\n"] {
            let draft = rows.joined(separator: newline), source = draft as NSString, lines = EditorLineIndex(draft)
            func find(_ line: Int, _ spelling: String, toward direction: EditorDraftReferenceDirection = .references) throws -> EditorDraftReferenceResult {
                guard let row = lines.contentRange(at: line - 1) else { throw Failure(stage: "protobuf-reference-line") }
                let result = source.range(of: spelling, options: .literal, range: row)
                guard result.location != NSNotFound else { throw Failure(stage: "protobuf-reference-spelling") }
                return EditorProtobufReferences.find(in: draft, at: result.location, toward: direction, cancelled: { false })
            }
            guard case .matches(".work.sample.Type", let outer, false) = try find(4, "Type"),
                  case .matches(".work.sample.Container.Type", let nested, false) = try find(8, "Type"),
                  case .matches(".work.sample.State", let state, false) = try find(5, "State") else {
                throw Failure(stage: "protobuf-reference-resolves-type")
            }
            try need(outer.map(\.line) == [9, 12, 15] && nested.map(\.line) == [8, 10, 11, 15] && state.map(\.line) == [10],
                "protobuf-reference-lexical-shadow-map-oneof-and-rpc")
            try need(outer[0].offset == source.range(of: ".work.sample.Type").location
                && nested[0].offset == source.range(of: "Type local_type").location, "protobuf-reference-utf16-offsets")
            guard case .matches(".work.sample.Container.Type", let localTarget, false) = try find(8, "Type", toward: .target),
                  case .matches(".work.sample.Type", let globalTarget, false) = try find(9, ".work.sample.Type", toward: .target),
                  case .matches(".work.sample.State", let enumTarget, false) = try find(10, "State", toward: .target),
                  let nestedDeclaration = lines.contentRange(at: 6) else { throw Failure(stage: "protobuf-reference-type-targets") }
            try need(localTarget.map(\.offset) == [source.range(of: "Type", range: nestedDeclaration).location]
                && globalTarget.map(\.offset) == [source.range(of: "message Type").location + "message ".utf16.count]
                && enumTarget.map(\.line) == [5], "protobuf-reference-exact-shadowed-declaration")
            guard case .unavailable = try find(3, "Type"), case .unavailable = try find(11, "Type fake"),
                  case .unavailable = try find(12, "opaque"), case .unavailable = try find(8, "local_type") else {
                throw Failure(stage: "protobuf-reference-refuses-comment-string-and-field-name")
            }
            let imports = "import 'other.proto';" + newline + draft
            let imported = imports as NSString
            guard case .unavailable = EditorProtobufReferences.find(in: imports,
                    at: imported.range(of: "Type local_type").location, cancelled: { false }),
                  case .matches(".work.sample.Type", let explicit, false) = EditorProtobufReferences.find(in: imports,
                    at: imported.range(of: ".work.sample.Type").location, cancelled: { false }), explicit.count == 3 else {
                throw Failure(stage: "protobuf-reference-imports-use-absolute-names")
            }
            let unresolved = imports + newline + "message Extra { .another.External missing = 1; }"
            guard case .unavailable = EditorProtobufReferences.find(in: imports,
                    at: imported.range(of: "Type local_type").location, toward: .target, cancelled: { false }),
                  case .matches(".work.sample.Type", let importedTarget, false) = EditorProtobufReferences.find(in: imports,
                    at: imported.range(of: ".work.sample.Type").location, toward: .target, cancelled: { false }),
                  importedTarget.map(\.line) == [5],
                  case .unavailable = EditorProtobufReferences.find(in: unresolved,
                    at: (unresolved as NSString).range(of: ".another.External").location, toward: .target, cancelled: { false }) else {
                throw Failure(stage: "protobuf-reference-target-is-declared-in-the-current-draft")
            }
            guard case .unavailable = EditorProtobufReferences.find(in: draft + "\n/* unclosed",
                    at: source.range(of: "Type").location, cancelled: { false }),
                  case .unavailable = EditorProtobufReferences.find(in: draft,
                    at: source.range(of: "Type").location, cancelled: { true }) else {
                throw Failure(stage: "protobuf-reference-completeness-and-cancellation")
            }
        }
        let fields = (1...129).map { "Node node\($0) = \($0);" }.joined(separator: "\n")
        let many = "message Node {}\nmessage Uses {\n" + fields + "\n}"
        let selected = (many as NSString).range(of: "Node").location
        guard case .matches(".Node", let retained, true) = EditorProtobufReferences.find(in: many, at: selected, cancelled: { false }),
              retained.count == EditorDraftReferenceResult.maximumMatches else { throw Failure(stage: "protobuf-reference-result-cap") }
    }

    private static func verifyNushellSyntaxModel() throws {
        let rows = [
            "#!/usr/bin/env -S nu", "# TODO Generated outline", "module helpers {",
            #"    export def --wrapped --env "show reports" [name: string, ...args]: string -> string {"#,
            #"        let raw = r##'Before r#' and ' { } [ ] '# after'##"#,
            #"        let text = $"👍 (($"item ($name)") + (")"))""#,
            #"        let paired = "[{key:"value"}]""#,
            "        let records = [",
            "            def hidden [] { 123 }",
            "        ]",
            "        $text",
            "    }",
            #"    export extern "git status" [--short]"#,
            "    alias opened = ls",
            "    export type Report = record<count: int>",
            "}",
            "module inline { export def hello [] { 1 } }",
            "def typed []: [",
            "    string -> int",
            "] {",
            "    1",
            "}",
        ]
        for newline in ["\n", "\r\n"] {
            let text = rows.joined(separator: newline), lines = EditorLineIndex(text), source = text as NSString
            let syntax = TextSyntax.color(text, language: .nushell)
            guard case .tokens(let tokens) = syntax,
                  let delimiters = EditorDelimiterWalk.capture(in: text, syntax: syntax, language: .nushell, cancelled: { false })
            else { throw Failure(stage: "nushell-token-shape") }
            let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .nushell,
                lines: lines, preparedDelimiters: delimiters, cancelled: { false })
            try need(outline.availability == .ready && outline.entries.map(\.title) == [
                "helpers", "show reports", "git status", "opened", "Report", "inline", "hello", "typed",
            ] && outline.entries.map(\.depth) == [0, 1, 1, 1, 1, 0, 1, 0], "nushell-nested-static-declarations")
            let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
            try need(strings.contains(#"r##'Before r#' and ' { } [ ] '# after'##"#)
                && strings.contains(#"$"👍 (($"item ($name)") + (")"))""#)
                && strings.contains(#""[{key:"value"}]""#)
                && tokens.contains { $0.kind == .property && source.substring(with: $0.range) == "$text" },
                "nushell-opaque-raw-quoted-and-interpolated-words")
            let folds = EditorFoldIndex(delimiters.pairs, scopes: outline.scopes, lines: lines, text: text)
            try need(folds.byLine[3] != nil && folds.byLine[4] != nil && folds.byLine[20] != nil
                && folds.byLine[5] == nil && folds.byLine[6] == nil && folds.byLine[7] == nil,
                "nushell-folds-code-only")
            let rawBrace = source.range(of: "{ } [ ]").location
            try need(delimiters.matches.matchingOffsets(at: .init(location: rawBrace, length: 1)) == nil,
                "nushell-raw-braces-dont-match")
            try need(TextSyntaxLanguage.detected(in: text) == .nushell, "nushell-shebang")
        }
        let damaged = "def good [] {}\nlet rows = [\n def hidden [] { 1 }\n"
        let partial = EditorDocumentOutline.prepare(text: damaged, syntax: TextSyntax.color(damaged, language: .nushell),
            language: .nushell, lines: .init(damaged), cancelled: { false })
        try need(partial.availability == .limited && partial.entries.map(\.title) == ["good"], "nushell-incomplete-container")
        try need(TextSyntax.color(damaged, language: .nushell, cancelled: { true }) == .plain(.cancelled), "nushell-cancellation")
        try need(EditorOpeningSupport.syntax(forFilename: "Profile.NU") == .nushell
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Profile.NU") == .nushell
            && EditorOpeningSupport.recommendedTarget(for: "nu") == .traverse && TextSyntaxLanguage.nushell.lineCommentStyle == .hash,
            "nushell-file-admission")
    }

    private static func verifyScalaSyntaxModel() throws {
        let rows = [
            "#!/usr/bin/env scala", "package browser.qa", "/* outer", "  /* nested { */", "  class Hidden { }", "*/",
            "final case class Asset(name: String):", "  def display(): String =",
            #"    s"$"quoted$" $$ ${if true then "}" else s"${name}"}""#,
            #"  val plain = "${uninterpreted}""#, "  val `fold state` = '{'",
            "  val multiline = \"\"\"body", "    class Fake { }", "  \"\"\"",
            "end Asset", "object Pipeline {", "  lazy val ready =", "    val inner = 1", "    inner",
            "  def finish() = {", "    4", "  }", "}", "extension (name: String)", "  def fullName: String = name",
            "end extension", "given target: Int = 1", "val stored = 'symbol",
        ]
        for newline in ["\n", "\r\n"] {
            let draft = rows.joined(separator: newline), lines = EditorLineIndex(draft), source = draft as NSString
            let syntax = TextSyntax.color(draft, language: .scala)
            guard case .tokens(let tokens) = syntax,
                  let containers = EditorDelimiterWalk.capture(in: draft, syntax: syntax, language: .scala, cancelled: { false })
            else { throw Failure(stage: "scala-token-shape") }
            let outline = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .scala, lines: lines,
                preparedDelimiters: containers, cancelled: { false })
            try need(outline.availability == .ready && outline.entries.map(\.title) == [
                "browser.qa", "Asset", "display", "plain", "`fold state`", "multiline", "Pipeline", "ready", "inner",
                "finish", "extension", "fullName", "target", "stored",
            ] && outline.entries.map(\.depth) == [0, 0, 1, 1, 1, 1, 0, 1, 2, 1, 0, 1, 0, 0], "scala-outline-declarations")
            let folds = EditorFoldIndex(containers.pairs, scopes: outline.scopes, lines: lines, text: draft)
            try need(folds.byLine[7].map { NSMaxRange($0.hidden) == lines.start(ofLine: 15) } == true
                && folds.byLine[8] != nil && folds.byLine[16] != nil && folds.byLine[17] != nil
                && folds.byLine[20] != nil && folds.byLine[24] != nil && folds.byLine[12] == nil,
                "scala-checked-indent-and-brace-folds")
            let quoted = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
            let nested = source.range(of: #"${if true then "}" else s"${name}"}"#).location
            try need(quoted.contains { $0.contains("quoted") && $0.contains("else s") && $0.hasSuffix("}\"") }
                && quoted.contains { $0.contains("class Fake { }") }
                && containers.matches.matchingOffsets(at: .init(location: nested + 1, length: 1)) == nil
                && TextSyntaxLanguage.detected(in: draft) == .scala, "scala-opaque-strings-and-shebang")
        }
        let incomplete = "object Good {}\nval q = \"\"\"\nobject Hidden {}"
        let partial = EditorDocumentOutline.prepare(text: incomplete, syntax: TextSyntax.color(incomplete, language: .scala),
            language: .scala, lines: .init(incomplete), cancelled: { false })
        try need(partial.entries.map(\.title) == ["Good", "q"], "scala-incomplete-triple-string")
        for ambiguous in ["val document = <node>text</node>", "val quoted = '{ 44 }", #"object \u0041 {}"#,
                          #"val text = s"${ <node /> }""#] {
            let syntax = TextSyntax.color(ambiguous, language: .scala)
            try need(syntax == .plain(.ambiguousScalaStructure), "scala-ambiguous-structure")
        }
        try need(TextSyntax.color(incomplete, language: .scala, cancelled: { true }) == .plain(.cancelled)
            && ["Example.SCALA", "build.sbt"].allSatisfy {
                EditorOpeningSupport.syntax(forFilename: $0) == .scala && EditorOpeningSupport.inlineSourceLanguage(forFilename: $0) == .scala
            } && TextSyntaxLanguage.scala.lineCommentStyle == .slash && EditorBracketNavigation.supports(.scala),
            "scala-opening-and-commands")
        try verifyProjectDeclarationFilenameAdmission(.scala, named: ["Example.scala", "build.sbt"], excluding: "Build.groovy")
    }

    private static func verifyGroovySyntaxModel() throws {
        let rows = [
            "#!/usr/bin/env groovy", "final class Worker extends Object {", "    static def scan(input) {",
            "        def ratio = (84", "            / 2)",
            #"        def pattern = ~/qu\/arter${value("}")}[a-z]{2}/"#,
            "        def triple = \"\"\"generated", "            class Hidden1 { }", "        \"\"\"",
            "        def fixed = '''another", "            def Hidden2() { }", "        '''",
            "        def raw = $/", #"            ${value("}/$")} $/$$"#, "            stage('Hidden3') { }", "        /$",
            #"        def doubleQuoted = "value ${map("{", "}")}""#,
            "        return ratio", "    }", "}", "record Check(String label) { }",
            "def check = tasks.register('check')", "tasks.register('verification', Copy) {", "    from('src')", "}",
            "task legacy(type: Copy) {", "    into('build')", "}", "pipeline {", "    stages {",
            "        stage('Unit & smoke 🧭') {", "            steps { echo 'ok' }", "        }",
            #"        stage("${params.STAGE}") { }"#,
            "    }", "}", "helper.stage('Not a declaration') { }", "// def commented() { }",
        ]
        for newline in ["\n", "\r\n"] {
            let text = rows.joined(separator: newline), lines = EditorLineIndex(text), source = text as NSString
            let syntax = TextSyntax.color(text, language: .groovy)
            guard case .tokens(let tokens) = syntax,
                  let delimiters = EditorDelimiterWalk.capture(in: text, syntax: syntax, language: .groovy, cancelled: { false })
            else { throw Failure(stage: "groovy-token-shape") }
            let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .groovy,
                lines: lines, preparedDelimiters: delimiters, cancelled: { false })
            try need(outline.availability == .ready && outline.entries.map(\.title) == [
                "Worker", "scan", "Check", "check", "verification", "legacy", "Unit & smoke 🧭",
            ] && outline.entries.map(\.depth) == [0, 1, 0, 0, 0, 0, 0], "groovy-static-structure")
            let strings = tokens.filter { $0.kind == .string }.map { source.substring(with: $0.range) }
            try need(strings.contains(#"/qu\/arter${value("}")}[a-z]{2}/"#)
                && strings.contains { $0.hasPrefix("$/") && $0.hasSuffix("/$") && $0.contains("stage('Hidden3')") }
                && strings.contains { $0.hasPrefix("\"\"\"") && $0.contains("class Hidden1") }
                && strings.contains { $0.hasPrefix("'''") && $0.contains("def Hidden2()") }, "groovy-opaque-literals")
            let division = source.range(of: "/ 2)").location
            try need(tokens.contains { $0.kind == .punctuation && $0.range == NSRange(location: division, length: 1) },
                "groovy-multiline-division")
            let folds = EditorFoldIndex(delimiters.pairs, scopes: outline.scopes, lines: lines, text: text)
            try need(folds.byLine[2] != nil && folds.byLine[31] != nil && folds.byLine[8] == nil && folds.byLine[15] == nil,
                "groovy-folds-code-only")
            let hidden = source.range(of: "{ }", options: [], range: source.range(of: "class Hidden1 { }")).location
            try need(delimiters.matches.matchingOffsets(at: .init(location: hidden, length: 1)) == nil,
                "groovy-string-brace-has-no-pair")
            try need(TextSyntaxLanguage.detected(in: text) == .groovy, "groovy-shebang")
        }
        let partial = "class Good { }\nclass Incomplete {\n  def hidden = '''unterminated\nclass Fake { }"
        let outline = EditorDocumentOutline.prepare(text: partial, syntax: TextSyntax.color(partial, language: .groovy),
            language: .groovy, lines: .init(partial), cancelled: { false })
        try need(outline.availability == .limited && outline.entries.map(\.title) == ["Good"], "groovy-partial-source")
        try need(TextSyntax.color(partial, language: .groovy, cancelled: { true }) == .plain(.cancelled), "groovy-cancellation")
        try need(["build.gradle", "Example.GROOVY", "Jenkinsfile"].allSatisfy {
            EditorOpeningSupport.syntax(forFilename: $0) == .groovy && EditorOpeningSupport.inlineSourceLanguage(forFilename: $0) == .groovy
        } && EditorOpeningSupport.syntax(forFilename: "build.gradle.kts") == .kotlin
            && TextSyntaxLanguage.groovy.lineCommentStyle == .slash, "groovy-file-admission")
        try verifyProjectDeclarationFilenameAdmission(.groovy, named: ["Example.groovy", "build.gradle", "Jenkinsfile"], excluding: "build.gradle.kts")
    }

    private static func verifyProjectDeclarationFilenameAdmission(_ language: TextSyntaxLanguage, named names: [String], excluding other: String) throws {
        let name = FilenameMatching.NavigationQuery("example")
        let request = try EditorProjectTextSearch.metadataRequest(for: .declarations(name), language: language)
        func row(_ name: String) -> FileEntry {
            .init(url: URL(fileURLWithPath: "/generated").appendingPathComponent(name), name: name, kind: .file, byteCount: 20)
        }
        try need(EditorProjectTextSearch.languages(declarationsOnly: true).contains(language)
            && names.allSatisfy { request.matches(row($0)) } && !request.matches(row(other)),
            "Project Declaration Search offers the language and recognizes its source filenames")
    }

    private static func verifyGherkinSyntaxModel() throws {
        let rows = [
            "# language: en", "@qa @desktop", "Feature: Browser state 🧭", "  Scenario: Root",
            "    Given a browser", "      \"\"\"", "      Feature: Quoted only", "      @inside", "      \"\"\"",
            "    And a checked table", #"      | a\|b | c |"#, "  @slow", "  Rule: Remote",
            "    Background: Setup", "      * prepare a pane", "    Scenario Template: Use a file",
            "      When opening <file>", "        ```text", "        Examples: Inside a doc string", "        ```",
            "      Examples:", "        | file |", "        | first |", "      Scenarios: Alternate", "        | file |",
            "    Example: Final", "      Then show the result",
        ]
        for newline in ["\n", "\r\n"] {
            let draft = rows.joined(separator: newline), lines = EditorLineIndex(draft), source = draft as NSString
            let (syntax, outline) = EditorGherkinSyntax.prepare(draft, lines: lines, cancelled: { false })
            let names = ["Browser state 🧭", "Root", "Remote", "Setup", "Use a file", "Examples", "Alternate", "Final"]
            try need(outline.availability == .ready && outline.entries.map(\.title) == names
                && outline.entries.map(\.depth) == [0, 1, 1, 2, 2, 3, 3, 2], "gherkin-header-hierarchy")
            let tags = lines.start(ofLine: 12)
            let rootScope = outline.scopes.first { $0.entry.title == "Root" }
            let folds = EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: draft)
            try need(rootScope?.end == tags && folds.byLine[4].map { NSMaxRange($0.hidden) == tags } == true
                && folds.byLine[16] != nil && folds.byLine[21] != nil, "gherkin-fold-preserves-following-tags")
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "gherkin-token-shape") }
            let properties = tokens.filter { $0.kind == .property }.map { source.substring(with: $0.range) }
            let dataPipe = source.range(of: #"\|"#).location + 1
            try need(properties == ["@qa", "@desktop", "@slow", "<file>"]
                && !tokens.contains { $0.kind == .punctuation && $0.range.location == dataPipe }
                && tokens.contains { $0.kind == .string && source.substring(with: $0.range) == "Feature: Quoted only" }
                && tokens.contains { $0.kind == .string && source.substring(with: $0.range) == "Examples: Inside a doc string" },
                "gherkin-treats-tables-and-docstrings-as-data")
            let inEditor = EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .gherkin, lines: lines, cancelled: { false })
            try need(TextSyntax.color(draft, language: .gherkin) == syntax && inEditor == outline, "gherkin-editor-preparation-routes")
        }
        let foreign = "# language: fr\nFeature: No English fallback\n  Scenario: Unclaimed"
        let foreignOutline = EditorGherkinSyntax.prepare(foreign, lines: .init(foreign), cancelled: { false }).1
        let partial = "Feature: In progress\n Scenario: Draft\n   Given an example\n      \"\"\"\n Rule: Within a quote"
        let partialOutline = EditorGherkinSyntax.prepare(partial, lines: .init(partial), cancelled: { false }).1
        let cancelled = EditorGherkinSyntax.prepare(partial, lines: .init(partial), cancelled: { true })
        try need(foreignOutline.availability == .limited && foreignOutline.entries.isEmpty && foreignOutline.scopes.isEmpty
            && partialOutline.availability == .limited && partialOutline.entries.map(\.title) == ["In progress", "Draft"]
            && partialOutline.scopes.isEmpty && cancelled.0 == .plain(.cancelled), "gherkin-uncertain-structure-withholds-folds")
        try need(EditorOpeningSupport.syntax(forFilename: "Browse.FEATURE") == .gherkin
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Browse.FEATURE") == .gherkin
            && EditorOpeningSupport.recommendedTarget(for: "feature") == .traverse, "gherkin-file-admission")
    }

    private static func verifyNginxSyntaxModel() throws {
        let rows = [
            "# Generated 🧭 ignored { } ;", "http {", "    include /generated/inert.conf;", "    server {",
            #"        location ~ "/a{1,3};#/" {"#, "            return 200 ${request_id};", "        }",
            #"        set $sample escaped\;delimiter;"#, "    }", "    upstream demo { server 127.0.0.1; }", "}",
        ]
        for separator in ["\n", "\r\n"] {
            let text = rows.joined(separator: separator)
            let lines = EditorLineIndex(text)
            let (syntax, outline) = EditorNginxSyntax.prepare(text, lines: lines, cancelled: { false })
            try need(outline.entries.map(\.title) == ["http", "server", "location", "upstream"]
                && outline.entries.map(\.depth) == [0, 1, 2, 1]
                && outline.entries.map(\.line) == [2, 4, 5, 10], "nginx-checked-blocks")
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "nginx-token-shape") }
            let source = text as NSString
            try need(tokens.contains { $0.kind == .string && source.substring(with: $0.range) == "${request_id}" }
                && tokens.contains { $0.kind == .string && source.substring(with: $0.range) == #""/a{1,3};#/""# }
                && tokens.contains { $0.kind == .string && source.substring(with: $0.range) == #"escaped\;delimiter"# },
                "nginx-quoted-and-interpolated-values")
            let folds = EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: text)
            try need(Set(folds.byLine.keys) == [2, 4, 5], "nginx-complete-multiline-blocks")
            try need(TextSyntax.color(text, language: .nginx) == syntax, "nginx-syntax-route")
        }
        try need(EditorOpeningSupport.syntax(forFilename: "nginx.conf") == .nginx
            && EditorOpeningSupport.syntax(forFilename: "Site.NGINX.conf") == .nginx
            && EditorOpeningSupport.syntax(forFilename: "other.conf") != .nginx
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "nginx.conf") == nil,
            "nginx-explicit-name-family")
        let incomplete = #"server { set $var "unclosed"#
        let unclosed = EditorNginxSyntax.prepare(incomplete, lines: .init(incomplete), cancelled: { false })
        try need(unclosed.1.scopes.isEmpty, "nginx-incomplete-block-unfolded")
        let cancelled = EditorNginxSyntax.prepare("server {}", lines: .init("server {}"), cancelled: { true })
        try need(cancelled.0 == .plain(.cancelled) && cancelled.1.entries.isEmpty, "nginx-cancelled")
        let proxy = [
            "# 🧭 upstream app-api { server ignored; }", "http {", "    upstream app-api { server 127.0.0.1; }",
            #"    server { location / { proxy_pass "https://app-api/records"; } }"#,
            "    server { location /v2 { proxy_pass http://APP-API/latest; } }",
            "    server { location / { proxy_pass http://${dynamic}/records; } }", "}", "stream {",
            "    upstream app-api { server 127.0.0.1:80; }", "    server { proxy_pass app-api; }", "}",
        ].joined(separator: "\r\n")
        func target(_ matchedText: String, within text: String, offset: Int, line: Int?) throws {
            let range = (text as NSString).range(of: matchedText)
            try need(range.location != NSNotFound, "nginx-exact-fixture-caret")
            let result = EditorNginxSyntax.findUpstream(in: text, at: range.location + offset, cancelled: { false })
            switch (result, line) {
            case (.matches("app-api", let rows, false), let line?):
                try need(rows.map(\.line) == [line] && rows.allSatisfy {
                    (text as NSString).substring(with: .init(location: $0.offset, length: 7)) == "app-api"
                }, "nginx-jump-to-literal-in-correct-context")
            case (.unavailable, nil): break
            default: throw Failure(stage: "nginx-reference-boundary")
            }
        }
        try target("https://app-api", within: proxy, offset: 9, line: 3)
        try target("proxy_pass app-api", within: proxy, offset: 12, line: 9)
        try target("${dynamic}", within: proxy, offset: 3, line: nil)
        try target("/records", within: proxy, offset: 2, line: nil)
        try target("https://app-api", within: proxy + "}\r\n", offset: 9, line: nil)
        let fragment = "upstream app-api { server 127.0.0.1; }\nserver { location / { proxy_pass http://app-api; } }"
        try target("http://app-api", within: fragment, offset: 8, line: 1)
        try target("http://app-api", within: fragment + "\nupstream APP-API { server 127.0.0.1; }", offset: 8, line: nil)
        try target("http://app-api", within: fragment.replacingOccurrences(of: "app-api;", with: "app-api:80;"), offset: 8, line: nil)
        func references(_ needle: String, in text: String, offset: Int, expected: [Int]?) throws {
            let source = text as NSString, location = source.range(of: needle).location
            try need(location != NSNotFound, "nginx-reference-fixture-caret")
            let result = EditorNginxSyntax.findUpstream(in: text, at: location + offset, toward: .references, cancelled: { false })
            switch (result, expected) {
            case (.matches(_, let rows, false), let expected?):
                try need(rows.map(\.line) == expected && rows.allSatisfy {
                    source.substring(with: .init(location: $0.offset, length: 7)).lowercased() == "app-api"
                }, "nginx-literal-references-stay-in-the-selected-context")
            case (.unavailable, nil): break
            default: throw Failure(stage: "nginx-reference-list-boundary")
            }
        }
        try references("upstream app-api { server 127.0.0.1;", in: proxy, offset: 11, expected: [4, 5])
        try references("https://app-api", in: proxy, offset: 9, expected: [4, 5])
        try references("upstream app-api { server 127.0.0.1:80;", in: proxy, offset: 11, expected: [10])
        try references("upstream app-api { server 127.0.0.1;", in: fragment, offset: 11, expected: [2])
        try references("upstream app-api { server 127.0.0.1;", in: fragment + "\nupstream APP-API { server 2; }",
                       offset: 11, expected: nil)
        try references("${dynamic}", in: proxy, offset: 3, expected: nil)
    }

    private static func verifyRSyntaxModel() throws {
        let rows = [
            "# Generated 🧭 { ignored }", "outer <- function(x = c(1, 2L)) {", #"    raw <- r"--(literal #{"#,
            "    invisible <- function(z) {", #"    )--""#, #"    `inner {` = \(x) {"#, "        x + .5e-1i",
            "    }", "    inner %br{ace% x", "}", "short <- function(x) x", "local(", "    option = function(x) { x }", ")",
        ]
        for separator in ["\n", "\r\n"] {
            let text = rows.joined(separator: separator)
            let syntax = TextSyntax.color(text, language: .r)
            let lines = EditorLineIndex(text), source = text as NSString
            guard case .tokens(let tokens) = syntax,
                  let delimiters = EditorDelimiterWalk.capture(in: text, syntax: syntax, language: .r, cancelled: { false })
            else { throw Failure(stage: "R delimiters") }
            let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .r, lines: lines,
                                                        preparedDelimiters: delimiters, cancelled: { false })
            try need(outline.entries.map(\.title) == ["outer", "`inner {`", "short"]
                && outline.entries.map(\.line) == [2, 6, 11] && outline.entries.map(\.depth) == [0, 1, 0],
                "R named function declarations")
            let folds = EditorFoldIndex(delimiters.pairs, scopes: outline.scopes, lines: lines, text: text)
            try need(Set(folds.byLine.keys) == [2, 6] && outline.scopes.count == 2, "R complete functions fold")
            try need(tokens.contains { $0.kind == .string && source.substring(with: $0.range).contains("invisible <- function") }
                && tokens.contains { $0.kind == .property && source.substring(with: $0.range) == "%br{ace%" }
                && tokens.contains { $0.kind == .number && source.substring(with: $0.range) == ".5e-1i" },
                "R raw strings, custom infix operators and numbers")
        }
        let dangling = #"r"--( open"# + "\nfalseDeclaration <- function() { }"
        let withheld = EditorDocumentOutline.prepare(text: dangling, syntax: TextSyntax.color(dangling, language: .r),
            language: .r, lines: .init(dangling), cancelled: { false })
        try need(withheld.entries.isEmpty && TextSyntax.color("value", language: .r, cancelled: { true }) == .plain(.cancelled),
            "R unterminated raw string and cancelled input")
        try need(EditorOpeningSupport.syntax(forFilename: "Analysis.R") == .r
            && EditorOpeningSupport.syntax(forFilename: ".Rprofile") == .r
            && EditorOpeningSupport.syntax(forFilename: "Report.Rmd") == .markdown
            && EditorOpeningSupport.syntax(forFilename: "Report.qmd") == .markdown,
            "R, R Markdown and Quarto file admission")
        let markdown = "# Generated\n\n```{r analysis, echo=FALSE}\nreport <- function() { TRUE }\n```\n"
        guard case .document(let blocks) = EditorDocumentPreview.prepare(markdown, format: .markdown, cancelled: { false }),
              let code = blocks.first(where: { $0.kind == .code }) else { throw Failure(stage: "R Markdown code fence") }
        try need(code.codeTokens.contains { $0.kind == .keyword } && code.codeTokens.contains { $0.kind == .literal },
            "R Markdown highlights the rendered source without evaluating it")

        let declarations = #"fit.line <- function(data, offset = 0, ..., normalize = TRUE) { data }"# + "\n"
        func call(_ use: String) throws -> EditorCallParameterQuery.Result? {
            try lookupCallParameters(declarations + use, language: .r)
        }
        let ordered = try call("fit.line(1 > 0, ¦)"), laterTag = try call("fit.line(¦1, data = 2)")
        let exact = try call("fit.line(1, # Next named argument\n normalize = ¦FALSE)")
        try need(ordered?.argument == 2 && ordered?.candidates.first?.parameter == "offset = 0"
            && laterTag?.argument == 1 && laterTag?.candidates.first?.parameter == "offset = 0"
            && exact?.candidates.first?.parameter == "normalize = TRUE", "R reserves exact tags before matching positional arguments")
        let uncertain = try ["fit.line(norm = ¦TRUE)", "fit.line(..., ¦)", "fit.line(1, 2, ¦)", "fit.line('data' = 1, ¦)",
                             "fit.line(data = 1, data = ¦2)"].map(call)
        try need(uncertain.allSatisfy { $0?.candidates.count == 1 && $0?.candidates.first?.parameter == nil },
            "R partial tags, dots and ambiguous tags show the signature without guessing")
        let qualified = try ["stats::fit.line(¦1)", "pkg:: # Comment\nfit.line(¦1)", "scope$fit.line(¦1)", "scope@fit.line(¦1)"].map(call)
        try need(qualified.allSatisfy { $0 == nil }, "R package and member names do not resolve to a local declaration")
        let shorthand = try lookupCallParameters(#"short <- \(path) path"# + "\nshort(¦)", language: .r)
        let localFunction = #"outer <- function() {"# + "\n" + #"    add <- \(left, right) { left + right }"#
        let inside = try lookupCallParameters(localFunction + "\n    add(1, ¦)\n}", language: .r)
        let outside = try lookupCallParameters(localFunction + "\n}\nadd(1, ¦)", language: .r)
        try need(shorthand?.candidates.first?.parameter == "path" && inside?.candidates.first?.parameter == "right"
            && outside?.candidates.isEmpty == true, "R shorthand and nested function scope")
        let required = "fit.line <- function(data, scale = list(a = 1), ..., center) { data }\n"
        func fill(_ code: String) throws -> String? {
            try lookupCallParameters(code, language: .r, includesArgumentTemplates: true)?.candidates.first?.argumentTemplate?.text
        }
        try need(try fill(required + "result <- fit.line(¦)") == "data = <#data#>, center = <#center#>",
            "R fills exact required names before and after dots and skips defaults")
        let unavailable = try ["data |> # uses the first slot\nfit.line(¦)", "data %>% fit.line(¦)",
            "pkg::fit.line(¦)", "fit.line(¦data)", "fit.line <- substitute\nfit.line(¦)",
            "fit.line <- function(data) {data}\nfit.line(¦)"].map { try fill(required + $0) }
        try need(unavailable.allSatisfy { $0 == nil }, "R withholds pipes, qualified, nonempty and competing bindings")
        try need(try fill("f <- function(x = 1, ...) { x }\nf(¦)") == nil, "R does not fill optional-only calls")
    }

    private static func verifyJuliaSyntaxModel() throws {
        let backtick = String(UnicodeScalar(96))
        let rows = [
            "module Demo", "#= generated #= function withheld() end =# literal =#",
            "    mutable struct Cell{T}", "        value::T", "    end",
            "    abstract type Parent end", "    function collect!(values,", "        count::Int = 2)",
            "        range = values[begin:end]", #"        text = "$(string("end"))""#,
            "        command = " + backtick + #"echo $(string("end"))"# + backtick,
            "        character = '('", "        transpose = values'", "        symbol = :end",
            "        quote", "            abstract type HiddenParent end", "            function hidden() end", "        end",
            "        raw = raw" + String(repeating: "\"", count: 3),
            "            end inside raw",
            "        " + "\"\"\"",
            "        if true", "            return 0x1p-4 + 2.5f0", "        end", "    end", "end",
        ]
        for separator in ["\n", "\r\n"] {
            let text = rows.joined(separator: separator), lines = EditorLineIndex(text), source = text as NSString
            let syntax = TextSyntax.color(text, language: .julia)
            guard case .tokens(let tokens) = syntax,
                  let delimiters = EditorDelimiterWalk.capture(in: text, syntax: syntax, language: .julia, cancelled: { false })
            else { throw Failure(stage: "julia-delimiter-model") }
            let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .julia, lines: lines,
                preparedDelimiters: delimiters, cancelled: { false })
            try need(outline.entries.map(\.title) == ["Demo", "Cell", "Parent", "collect!"]
                && outline.entries.map(\.depth) == [0, 1, 1, 1] && outline.entries.map(\.line) == [1, 3, 6, 7],
                "julia-named-declarations-exclude-quotes")
            let scopes = outline.scopes
            let folds = EditorFoldIndex(delimiters.pairs, scopes: scopes, lines: lines, text: text)
            try need(scopes.count == 4 && scopes.last?.contentStartsAfterLine == 8 && Set(folds.byLine.keys) == [1, 3, 7],
                "julia-folds-after-complete-signature")
            func has(_ kind: TextSyntaxToken.Kind, _ matching: String) -> Bool {
                tokens.contains { $0.kind == kind && source.substring(with: $0.range).contains(matching) }
            }
            try need(has(.comment, "function withheld() end") && has(.string, #"$(string("end"))"#)
                && has(.string, backtick + "echo") && has(.string, "end inside raw") && has(.string, "'('")
                && has(.number, "0x1p-4") && has(.number, "2.5f0") && has(.property, "end"),
                "julia-literal-and-keyword-boundaries")
        }
        let partial = "function upcoming(x)\n  x + 1"
        let unclosed = EditorDocumentOutline.prepare(text: partial, syntax: TextSyntax.color(partial, language: .julia),
            language: .julia, lines: .init(partial), cancelled: { false })
        try need(unclosed.entries.first?.title == "upcoming" && unclosed.scopes.isEmpty
            && TextSyntax.color(partial, language: .julia, cancelled: { true }) == .plain(.cancelled),
            "julia-incomplete-block-withholds-fold")
        let deep = String(repeating: "#=", count: TextSyntax.maximumCommentNesting + 1)
        try need(TextSyntax.color(deep, language: .julia) == .plain(.commentNesting), "julia-comment-depth-bound")
        try need(EditorOpeningSupport.syntax(forFilename: "Analysis.JL") == .julia
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Analysis.JL") == .julia
            && TextSyntaxLanguage.julia.lineCommentStyle == .hash, "julia-preference-and-inline-routes")
        let markdown = "# Generated\n\n" + String(repeating: backtick, count: 3) + "{julia}\nmissing\n"
            + String(repeating: backtick, count: 3) + "\n"
        guard case .document(let blocks) = EditorDocumentPreview.prepare(markdown, format: .markdown, cancelled: { false }) else {
            throw Failure(stage: "julia-markdown-render")
        }
        try need(blocks.contains { $0.kind == .code && $0.codeTokens.contains { $0.kind == .literal } },
            "julia-markdown-code-is-static")

        let methods = """
        format!(x::T, pad = 3; width::Int = 8, shade = :light)::String where {T<:Real} = string(x)
        collect_pair(left,
                     right) where T = begin
            left + right
        end
        hint(; value = 1) = value
        compare(1) == compare(2)
        makekey(1) => makeval(2)
        T.method(x) = x
        quote
            ignored(x) = x
        end
        variadic(left, middle...; right = :blue) = left
        """
        let methodOutline = EditorDocumentOutline.prepare(text: methods, syntax: TextSyntax.color(methods, language: .julia),
            language: .julia, lines: .init(methods), cancelled: { false })
        try need(methodOutline.entries.map(\.title) == ["format!", "collect_pair", "hint", "variadic"]
            && methodOutline.scopes.map(\.entry.title) == ["collect_pair"]
            && methodOutline.scopes.first?.contentStartsAfterLine == 3, "julia-compact-methods-and-expression-body-folds")

        func call(_ use: String) throws -> EditorCallParameterQuery.Result? {
            try lookupCallParameters(methods + "\n" + use, language: .julia)
        }
        let slot = try call("format!(2 > 1, ¦; shade = :night)"), keyword = try call("format!(2, width = ¦12)")
        let shorthand = try call("hint(; val¦ue)"), combined = try call("collect_pair(1, ¦2)")
        try need(slot?.candidates.first?.parameter == "pad = 3" && keyword?.candidates.first?.parameter == "width::Int = 8"
            && shorthand?.argument == 1 && shorthand?.candidates.first?.parameter == "value = 1"
            && combined?.candidates.first?.parameter == "right", "julia-direct-call-positional-and-keyword-hints")
        let unclear = try ["format!(x..., ¦)", "format!(1; wi = ¦12)", "format!(1; width = 3, width = ¦4)",
            "variadic(1, ¦2)", "format!(1; ¦)"].map(call)
        try need(unclear.allSatisfy { $0?.candidates.count == 1 && $0?.candidates.first?.parameter == nil },
            "julia-does-not-guess-partial-keywords-or-splats")
        let qualified = try ["Base.format!(1, ¦2)", "lower.@format!(1, ¦2)", "format!.(1, ¦2)"].map(call)
        try need(qualified.allSatisfy { $0 == nil }, "julia-qualified-macro-and-broadcast-exclusion")
        let nested = "module Hidden\nlocalfn(x) = x\nend\nlocalfn(¦1)"
        try need(try lookupCallParameters(nested, language: .julia)?.candidates.isEmpty == true,
            "julia-no-method-candidates-from-other-modules")
        func fill(_ code: String) throws -> String? {
            try lookupCallParameters(code, language: .julia, includesArgumentTemplates: true)?.candidates.first?.argumentTemplate?.text
        }
        let mixed = "format!(record::Vector{Int}, extra = (1, 2); width::Int, color = :red, options...) = record\n"
        try need(try fill(mixed + "format!(¦)") == "<#record#>; width = <#width#>", "Julia retains the semicolon before required keywords")
        let long = "function format!(record::Vector{Int}; width::Int)\n    record\nend\nformat!(¦)"
        try need(try fill(long) == "<#record#>; width = <#width#>", "Julia observes the top-level symbol introduced by function")
        try need(try fill("top(; left, optional = 1, right) = left\ntop(¦)") == "; left = <#left#>, right = <#right#>",
            "Julia inserts keyword-only fields in order")
        try need(try fill("top(first, rest...; last) = first\ntop(¦)") == "<#first#>; last = <#last#>",
            "Julia omits variadic positional arguments")
        let unavailable = try ["Base.format!(¦)", "format!.(¦)", "format!(¦) #= comment =# do data\n    data\nend",
            "format!(¦data)", "format! = alternate\nformat!(¦)", "format!(rec) = rec\nformat!(¦)"].map { try fill(mixed + $0) }
        try need(unavailable.allSatisfy { $0 == nil }, "Julia withholds overloads, implicit arguments and ambiguous bindings")
        let enclosed = try fill("let\n    localfn(record) = record\nend\nlocalfn(¦)")
        let location = try fill(mixed + "let\n    format!(¦)\nend")
        try need(enclosed == nil && location == nil, "Julia does not fill across lexical block boundaries")
    }

    private static func verifyCalendarSyntaxModel() throws {
        let rows = ["begin:vcalendar", "VERSION:2.0", "PRODID:-//Traverse//Generated//EN", "BEGIN:VEVENT",
                    "DTSTART;TZID=Europe/Paris:20261128T100000", #"SUMMARY:Quarterly\, planning\N"#, " 🧭 meeting",
                    #"ATTENDEE;CN="Eve: QA":mailto:generated@example.test"#, "ATTACH:https://calendar.example.test/attachment",
                    "BEGIN:VALARM", "ACTION:DISPLAY", "END:VALARM", "END:VEVENT", "BEGIN:VTODO",
                    "SU", " MMARY:Review", "END:VTODO", "END:VCALENDAR"]
        for separator in ["\n", "\r\n"] {
            let text = rows.joined(separator: separator) + separator
            let lines = EditorLineIndex(text), source = text as NSString
            let colors = TextSyntax.color(text, language: .iCalendar)
            guard case .tokens(let tokens) = colors else { throw Failure(stage: "color-iCalendar-content-lines") }
            let outline = EditorDocumentOutline.prepare(text: text, syntax: colors, language: .iCalendar, lines: lines, cancelled: { false })
            try need(outline.diagnostic == nil && outline.entries.map(\.title) == ["VCALENDAR", "VEVENT · Quarterly, planning 🧭 meeting", "VALARM", "VTODO · Review"]
                && outline.entries.map(\.depth) == [0, 1, 2, 1], "calendar-component-outline-and-folded-names")
            try need(outline.entries[1].offset == source.range(of: "BEGIN:VEVENT").location && outline.entries[3].line == 14,
                "calendar-outline-jumps-to-physical-source")
            func has(_ value: String, _ kind: TextSyntaxToken.Kind) -> Bool {
                tokens.contains { $0.kind == kind && source.substring(with: $0.range) == value }
            }
            try need(has("VEVENT", .keyword) && has("20261128T100000", .number) && has(";CN=\"Eve: QA\"", .type)
                && has("mailto:generated@example.test", .string) && has("SU", .property) && has("MMARY", .property),
                "calendar-quote-aware-header-and-folded-utf16-ranges")
            let folds = EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: text)
            try need(Set(folds.byLine.keys) == Set([1, 4, 10, 14])
                && outline.scopes[1].end == source.range(of: "END:VEVENT").location,
                "calendar-folds-only-matched-components")
            let changed = text.replacingOccurrences(of: "END:VEVENT", with: "END:VJOURNAL")
            let mismatch = EditorContentLineSyntax.prepare(changed, format: .iCalendar, lines: .init(changed), cancelled: { false }).1
            try need(mismatch.diagnostic?.line == 13 && mismatch.scopes.map(\.entry.title) == ["VALARM"], "calendar-mismatched-close-is-not-foldable")
        }
        let second = "BEGIN:VCALENDAR\nBEGIN:X-TRAVERSE\nSUMMARY:Generated\nEND:X-TRAVERSE\nEND:VCALENDAR"
        let multiple = rows.joined(separator: "\n") + "\n" + second
        try need(EditorContentLineSyntax.prepare(multiple, format: .iCalendar, lines: .init(multiple), cancelled: { false }).1.entries.last?.title == "X-TRAVERSE · Generated"
            && TextSyntax.color(multiple, language: .iCalendar, cancelled: { true }) == .plain(.cancelled),
            "calendar-stream-extension-components-and-cancellation")
        let tooManyContinuations = "BEGIN:VCALENDAR\nSUMMARY:Generated\n" + String(repeating: " continuation\n", count: 128) + "END:VCALENDAR"
        try need(TextSyntax.color(tooManyContinuations, language: .iCalendar) == .plain(.tokenBudget)
            && EditorOpeningSupport.syntax(forFilename: "Generated.ICS") == .iCalendar
            && EditorOpeningSupport.recommendedTarget(for: "ics") == .systemDefault
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Generated.ics") == nil, "calendar-explicit-editor-route-and-fold-budget")
    }

    private static func verifyContactCardSyntaxModel() throws {
        let rows = ["\u{feff}begin:vcard", "VERSION:4.0", "F", #" N:Generated\, 🧭"#, "  Contact",
                    #"item1.EMAIL;X-LABEL="Work: test":generated@example.test"#,
                    "PHOTO:https://contacts.example.test/image", "end:vcard", "BEGIN:VCARD", "VERSION:3.0", "FN:Second", "END:VCARD"]
        let text = rows.joined(separator: "\r\n")
        let bytes = try TextDocumentValue.original(Data(text.utf8))
        let preferences = EditorPreferences(), filename = "Generated.VCF"
        try need(preferences.language(forFilename: filename) == .plain && preferences.canDetectLanguage(forFilename: filename)
            && EditorOpeningSupport.recommendedTarget(for: "vcf") == .systemDefault
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: filename) == nil
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Generated.vcard") == nil
            && EditorOpeningSupport.syntax(forFilename: "Generated.vcard") == .vCard, "contact-explicit-editor-route")
        let input = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: UUID(), text: bytes.text, format: bytes.format,
            language: preferences.language(forFilename: filename), detectsLanguage: preferences.canDetectLanguage(forFilename: filename))
        let result = EditorPreparationOwner.prepare(input, .init())
        guard case .presentation(let prepared) = result, case .tokens(let tokens) = prepared.syntax else {
            throw Failure(stage: "contact-checked-presentation")
        }
        let source = bytes.text as NSString
        try need(prepared.detectedLanguage == .vCard && prepared.outline.diagnostic == nil
            && prepared.outline.entries.map(\.title) == ["Generated, 🧭 Contact", "Second"]
            && prepared.outline.entries.map(\.kind) == [.contactCard, .contactCard]
            && prepared.outline.entries[1].offset == source.range(of: "BEGIN:VCARD").location
            && prepared.outline.scopes.count == 2 && prepared.folds?.byLine[9] != nil,
            "contact-checked-folds-and-physical-outline")
        func has(_ word: String, _ kind: TextSyntaxToken.Kind) -> Bool {
            tokens.contains { $0.kind == kind && source.substring(with: $0.range) == word }
        }
        try need(has("item1.", .type) && has("EMAIL", .property) && has(";X-LABEL=\"Work: test\"", .type)
            && has("https://contacts.example.test/image", .string) && has("F", .property) && has("N", .property),
            "contact-folded-property-ranges-and-inert-resource")
        try need(TextSyntaxLanguage.detected(in: "##unrelated-VCF\nName") == nil
            && TextSyntax.color(text, language: .vCard, cancelled: { true }) == .plain(.cancelled),
            "contact-marker-and-cancellation")
        for broken in ["BEGIN:VCARD\nFN:Test\nBEGIN:VCARD", "BEGIN:VCARD\nFN:Test\nEND:OTHER",
                       "item1.BEGIN:VCARD\nFN:Test\nEND:VCARD"] {
            let outline = EditorContentLineSyntax.prepare(broken, format: .vCard, lines: .init(broken), cancelled: { false }).1
            try need(outline.diagnostic != nil && outline.scopes.isEmpty, "contact-delimiters-must-match-without-nesting")
        }
    }

    private static func verifySubtitleSyntaxModel() throws {
        let srt = "1\n00:00:00,250 --> 00:00:01,800\nÉcho 🧭 <i>caption</i>\n\n2\n00:01:00,000 --> 00:01:00,400\nSecond cue"
        let timingTokens = TextSyntax.color(srt, language: .subRip)
        let lineIndex = EditorLineIndex(srt)
        let outline = EditorDocumentOutline.prepare(text: srt, syntax: timingTokens, language: .subRip, lines: lineIndex, cancelled: { false })
        let source = srt as NSString
        guard case .tokens(let spans) = timingTokens else { throw Failure(stage: "subtitle-token-preparation") }
        try need(outline.diagnostic == nil && outline.entries.map(\.line) == [2, 6]
            && outline.entries.map(\.offset) == ["00:00:00,250", "00:01:00,000"].map { source.range(of: $0).location }
            && spans.filter { $0.kind == .number }.count == 4, "subtitle-srt-tokens-and-cue-jumps")
        let selection = source.range(of: "Écho 🧭")
        let edit = try EditorSubtitleSyntax.shift(srt, format: .subRip, by: -250, selecting: selection)
        let shifted = source.replacingCharacters(in: edit.range, with: edit.text)
        try need(shifted == "1\n00:00:00,000 --> 00:00:01,550\nÉcho 🧭 <i>caption</i>\n\n2\n00:00:59,750 --> 00:01:00,150\nSecond cue"
            && edit.selection == selection, "subtitle-srt-shift-keeps-payloads-and-selection")

        let vtt = "WEBVTT - Generated\r\n\r\nNOTE Example\r\n00:00.100 --> 00:00.200\r\n\r\nSTYLE\r\n::cue { color: lime }\r\n\r\n"
            + "opening\r\n59:59.800 --> 59:59.900 align:start\r\nDépôt 🧭\r\n\r\n01:00:01.000 --> 01:00:02.500\r\nClosing\r\n"
        let original = vtt as NSString
        let vttResult = EditorSubtitleSyntax.prepare(vtt, format: .webVTT, lines: .init(vtt), cancelled: { false }).1
        try need(vttResult.entries.map(\.line) == [10, 13] && vttResult.diagnostic == nil, "subtitle-vtt-skips-inert-blocks")
        let selected = original.range(of: "Dépôt 🧭")
        let vttEdit = try EditorSubtitleSyntax.shift(vtt, format: .webVTT, by: 250, selecting: selected)
        let edited = original.replacingCharacters(in: vttEdit.range, with: vttEdit.text)
        let expected = vtt.replacingOccurrences(of: "59:59.800 --> 59:59.900", with: "01:00:00.050 --> 01:00:00.150")
            .replacingOccurrences(of: "01:00:01.000 --> 01:00:02.500", with: "01:00:01.250 --> 01:00:02.750")
        try need(edited.utf16.elementsEqual(expected.utf16)
            && (edited as NSString).substring(with: vttEdit.selection) == "Dépôt 🧭", "subtitle-vtt-extends-hour-and-preserves-settings-crlf")

        func refuses(_ reason: EditorSubtitleSyntax.ShiftFailure, in text: String, kind: EditorSubtitleSyntax.Format, by amount: Int) throws {
            do {
                _ = try EditorSubtitleSyntax.shift(text, format: kind, by: amount, selecting: .init(location: 0, length: 0))
                throw Failure(stage: "subtitle-shift-admitted-invalid-source")
            } catch let outcome as EditorSubtitleSyntax.ShiftFailure {
                try need(outcome == reason, "subtitle-shift-refusal-matches")
            }
        }
        try refuses(.outsideTimeline, in: srt, kind: .subRip, by: -251)
        try refuses(.invalidCue, in: srt.replacingOccurrences(of: "00:01:00,400", with: "00:00:59,900"), kind: .subRip, by: 250)
        try refuses(.invalidCue, in: srt.replacingOccurrences(of: "\n\n2", with: "\n2"), kind: .subRip, by: 250)
        try refuses(.inlineCueTimes, in: vtt.replacingOccurrences(of: "Dépôt", with: "<59:59.850>Dépôt"), kind: .webVTT, by: 250)
        try refuses(.limit, in: String(repeating: "x", count: (512 << 10) + 1), kind: .subRip, by: 250)
        try need(EditorSubtitleSyntax.parseShift("-250") == -250 && EditorSubtitleSyntax.parseShift("+1000") == 1_000
            && EditorSubtitleSyntax.parseShift("0") == nil && EditorSubtitleSyntax.parseShift("+99999999") == nil
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Generated.SRT") == .subRip
            && EditorOpeningSupport.recommendedTarget(for: "vtt") == .traverse, "subtitle-shift-input-and-file-admission")

        try need(EditorSubtitleSyntax.navigationTime(" 01:25,500 ", format: .subRip) == 85_500
            && EditorSubtitleSyntax.navigationTime("01:25", format: .webVTT) == 85_000
            && EditorSubtitleSyntax.navigationTime("02:01:25.500", format: .webVTT) == 7_285_500
            && EditorSubtitleSyntax.navigationTime("00:60", format: .webVTT) == nil
            && EditorSubtitleSyntax.navigationTime("100:00:01.000", format: .subRip) == nil, "subtitle-navigation-time-input")
        let firstOffset = source.range(of: "00:00:00,250").location
        let secondOffset = source.range(of: "00:01:00,000").location
        try need(try EditorSubtitleSyntax.locateCue(in: srt, format: .subRip, at: 250) == .active(offset: firstOffset, matching: 1)
            && EditorSubtitleSyntax.locateCue(in: srt, format: .subRip, at: 1_800) == .outsideCues
            && EditorSubtitleSyntax.locateCue(in: srt, format: .subRip, at: 60_000) == .active(offset: secondOffset, matching: 1),
            "subtitle-navigation-follows-the-half-open-cue-range")
        let overlapping = "WEBVTT\n\n00:01.000 --> 00:03.000\nEarly 🧭\n\n00:02.000 --> 00:04.000\nLate"
        try need(try EditorSubtitleSyntax.locateCue(in: overlapping, format: .webVTT, at: 2_000)
            == .active(offset: (overlapping as NSString).range(of: "00:01.000").location, matching: 2)
            && EditorSubtitleSyntax.locateCue(in: vtt, format: .webVTT, at: 150) == .outsideCues
            && EditorSubtitleSyntax.locateCue(in: overlapping + "\n\ninvalid cue", format: .webVTT, at: 2_000) == .invalidDraft,
            "subtitle-navigation-checks-overlaps-and-rejects-incomplete-drafts")

        let plain = "1\r\n00:00:00,250 --> 00:00:01,800\r\nÉcho 🧭\r\nSecond line\r\n\r\n2\r\n00:01:00,000 --> 00:01:00,400\r\nSecond cue"
        let converted = try EditorSubtitleSyntax.convert(plain, from: .subRip)
        let roundTrip = try EditorSubtitleSyntax.convert(converted, from: .webVTT)
        let expectedVTT = "WEBVTT\n\n1\n00:00:00.250 --> 00:00:01.800\nÉcho 🧭\nSecond line\n\n2\n00:01:00.000 --> 00:01:00.400\nSecond cue\n\n"
        try need(converted.utf16.elementsEqual(expectedVTT.utf16)
            && roundTrip == plain.replacingOccurrences(of: "\r\n", with: "\n") + "\n\n",
            "subtitle-conversion-preserves-milliseconds-and-plain-cue-text")
        try need(try EditorSubtitleSyntax.convert(overlapping, from: .webVTT)
            == "1\n00:00:01,000 --> 00:00:03,000\nEarly 🧭\n\n2\n00:00:02,000 --> 00:00:04,000\nLate\n\n",
            "subtitle-conversion-supplies-subrip-numbering-and-keeps-overlap")

        func conversionRefuses(_ reason: EditorSubtitleSyntax.ConversionFailure, _ draft: String,
                               _ format: EditorSubtitleSyntax.Format = .webVTT) throws {
            do {
                _ = try EditorSubtitleSyntax.convert(draft, from: format)
                throw Failure(stage: "subtitle-conversion-admitted-incompatible-source")
            } catch let outcome as EditorSubtitleSyntax.ConversionFailure {
                try need(outcome == reason, "subtitle-conversion-refusal-matches")
            }
        }
        try conversionRefuses(.formatSpecificContent, srt, .subRip)
        try conversionRefuses(.formatSpecificContent, overlapping.replacingOccurrences(of: "WEBVTT", with: "WEBVTT generated"))
        try conversionRefuses(.formatSpecificContent, overlapping.replacingOccurrences(of: "WEBVTT\n", with: "WEBVTT\nKind: subtitles\n"))
        try conversionRefuses(.formatSpecificContent, overlapping + "\n\nNOTE some text")
        try conversionRefuses(.formatSpecificContent, overlapping.replacingOccurrences(of: "00:03.000\n", with: "00:03.000 position:40%\n"))
        try conversionRefuses(.formatSpecificContent, overlapping.replacingOccurrences(of: "00:01.000", with: "opening\n00:01.000"))
        try conversionRefuses(.unsortedTimes, "WEBVTT\n\n00:02.000 --> 00:03.000\nFirst\n\n00:01.000 --> 00:04.000\nSecond")
        try conversionRefuses(.outsideTimeline, "WEBVTT\n\n100:00:00.000 --> 100:00:01.000\nBeyond")
        try conversionRefuses(.noCues, "WEBVTT\n\n")
    }

    private static func verifyJustfileSyntaxModel() throws {
        let template = #"""
        # 🧭 Generated recipes
        set shell := ["sh", "-c"]
        label := "🎨 : ink"
        script := '''
        hidden:
          echo something
        '''
        [private]
        @paint-frame $color='cyan:sun' *parts: setup (print label)
          @printf '%s\n' {{ color }}
          @printf '%s\n' {{{{ escaped }}
          @printf '%s\n' {{ 'leave {{ phantom }} inert' }}
          @echo 'finish'

        setup:
          @echo ready
        alias tint := paint-frame
        mod? extras 'extra.just'
        import? 'common.just'
        """#
        let expected = ["set shell", "label", "paint-frame", "setup", "alias tint", "mod extras", "import"]
        for newline in ["\n", "\r\n"] {
            let text = template.replacingOccurrences(of: "\n", with: newline)
            let native = text as NSString
            let lines = EditorLineIndex(text)
            let syntax = TextSyntax.color(text, language: .justfile)
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "Justfile lexical model") }
            let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .justfile,
                lines: lines, cancelled: { false })
            try need(outline.availability == .ready && outline.entries.map(\.title) == expected,
                "just-literal-targets-ignore-multiline-strings-and-body")
            try need(outline.entries[2].offset == native.range(of: "paint-frame").location
                && outline.entries[3].offset == native.range(of: "setup:").location
                && Set(EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: text).byLine.keys) == [9, 15],
                "just-exact-utf16-jumps-and-recipe-folds")
            try need(tokens.contains { $0.kind == .property && native.substring(with: $0.range) == "color" }
                && tokens.contains { $0.kind == .string && native.substring(with: $0.range) == "'cyan:sun'" }
                && !tokens.contains { native.substring(with: $0.range) == "escaped" || native.substring(with: $0.range) == "phantom" },
                "just-literal-interpolation-only")
        }
        let draft = try TextDocumentValue.original(Data(template.utf8))
        let request = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: UUID(), text: draft.text,
            format: draft.format, language: .justfile, options: .init(documentPreview: .justfile))
        guard case .presentation(let prepared) = EditorPreparationOwner.prepare(request, .init()),
              let preview = prepared.documentPreview, case .document(let rows) = preview.value else {
            throw Failure(stage: "Justfile recipe structure")
        }
        try need(preview.format == .justfile && rows.compactMap { $0.spans.first?.text } == expected
            && rows[2].sourceOffset == prepared.outline.entries[2].offset
            && prepared.folds?.byLine.count == 2 && prepared.value.encoded == draft.encoded,
            "just-prepared-editor-presentation-and-linked-recipe-preview")
        let partial = "known:\n  @echo ready\nscript := '''\nnot-a-recipe:\n"
        let limited = EditorJustfileSyntax.prepare(partial, lines: .init(partial), cancelled: { false }).1
        try need(limited.availability == .limited && limited.entries.map(\.title) == ["known"] && limited.scopes.count == 1
            && TextSyntax.color(template, language: .justfile, cancelled: { true }) == .plain(.cancelled)
            && TextSyntax.color(String(repeating: " ", count: EditorDocumentPreview.maximumBytes + 1),
                language: .justfile) == .plain(.tokenBudget), "just-partial-source-and-limits")
        try need(["Justfile", ".JUSTFILE", "ci.just"].allSatisfy {
            EditorOpeningSupport.syntax(forFilename: $0) == .justfile && EditorOpeningSupport.inlineSourceLanguage(forFilename: $0) == .justfile
        } && TextSyntaxLanguage.justfile.lineCommentStyle == nil, "just-filename-admission")
    }

    private static func verifyCMakeCommandModel() throws {
        let template = #"""
        # 🧭 VerifyOutput()
        #[=[
        VerifyOutput()
        ]=]
        function(VerifyOutput target)
          set(note [=[VerifyOutput()]=])
        endfunction(VerifyOutput)
        macro(Bench)
          VERIFYOUTPUT()
        endmacro()
        BENCH ()
        VeRiFyOuTpUt ("target with spaces")
        """#
        for newline in ["\n", "\r\n"] {
            let draft = template.replacingOccurrences(of: "\n", with: newline), source = draft as NSString
            let call = source.range(of: "VeRiFyOuTpUt"), declaration = source.range(of: "VerifyOutput target").location
            func find(_ offset: Int, _ direction: EditorDraftReferenceDirection) -> EditorDraftReferenceResult {
                EditorCMakeSyntax.findReference(in: draft, at: offset, toward: direction, cancelled: { false })
            }
            guard case .matches(let name, let definition, false) = find(NSMaxRange(call), .target),
                  case .matches("VerifyOutput", let calls, false) = find(declaration + 1, .references),
                  case .matches("Bench", let macro, false) = find(source.range(of: "BENCH").location, .target)
            else { throw Failure(stage: "CMake local declaration and calls") }
            try need(name == "VerifyOutput" && definition.map(\.offset) == [declaration]
                && calls.map(\.line) == [9, 12] && macro.map(\.line) == [8], "cmake-case-insensitive-exact-offsets")
            guard case .unavailable = find(source.range(of: "VerifyOutput()").location, .target) else {
                throw Failure(stage: "CMake comment remains inert")
            }
        }
        let suffix = "\nVeRiFyOuTpUt()"
        let ambiguous = template + "\nmacro(verifyoutput)\nendmacro()" + suffix
        let unfinished = "function(verifyoutput)" + suffix
        for draft in [ambiguous, unfinished] {
            guard case .unavailable = EditorCMakeSyntax.findReference(in: draft, at: draft.utf16.count - 4,
                toward: .target, cancelled: { false }) else { throw Failure(stage: "CMake ambiguous or unfinished declaration") }
        }
        let repeated = template + String(repeating: suffix, count: 130)
        let caret = (repeated as NSString).range(of: "VeRiFyOuTpUt").location
        guard case .matches("VerifyOutput", let bounded, true) = EditorCMakeSyntax.findReference(in: repeated, at: caret,
            toward: .references, cancelled: { false }), bounded.count == EditorDraftReferenceResult.maximumMatches,
            case .unavailable = EditorCMakeSyntax.findReference(in: repeated, at: caret, toward: .references, cancelled: { true })
        else { throw Failure(stage: "CMake command bounds and cancellation") }

        let arguments = """
        function(FindInputs Source Limit)
        endfunction(FindInputs)
        macro(ReviewTarget Name)
        endmacro()
        FINDINPUTS (   )
        reviewtarget(\t )
        FindInputs(ready 7)
        message("FINDINPUTS (quoted)")
        """.replacingOccurrences(of: "\n", with: "\r\n")
        func ask(_ marker: String, in draft: String = arguments, inserting: Bool = false, cancelled: Bool = false)
            -> EditorCallParameterQuery.Result? {
            let position = (draft as NSString).range(of: marker).location
            guard position != NSNotFound, case .tokens(let tokens) = TextSyntax.color(draft, language: .cmake) else { return nil }
            let outline = EditorCMakeSyntax.outline(draft as NSString, lines: .init(draft), tokens: tokens, cancelled: { false })
            return EditorCallParameterQuery(text: draft, tokens: tokens, outline: outline, language: .cmake,
                caret: position).matches(includeArgumentTemplates: inserting, cancelled: { cancelled })
        }
        guard let planned = ask("   )", inserting: true), let range = planned.emptyArguments,
              let completion = planned.candidates.first?.argumentTemplate,
              let insertion = Range(range, in: arguments) else { throw Failure(stage: "CMake checked argument proposal") }
        var filled = arguments
        filled.replaceSubrange(insertion, with: completion.text)
        var fields = completion.positions(startingAt: range.location)
        let first = (filled as NSString).substring(with: fields.current)
        let second = (filled as NSString).substring(with: fields.step(forward: true).selection)
        let exit = fields.step(forward: true)
        try need(planned.name == "FINDINPUTS" && planned.candidates.first?.signature == "FindInputs(Source Limit)"
            && filled.contains("FINDINPUTS (<#Source#> <#Limit#>)") && first == "<#Source#>" && second == "<#Limit#>"
            && exit.finished && exit.selection.location == range.location + completion.text.utf16.count + 1,
            "CMake positional fields preserve formals and use whitespace separators")
        try need(ask("\t )", inserting: true)?.candidates.first?.argumentTemplate?.text == "<#Name#>"
            && ask("ready 7")?.candidates.first?.signature == "FindInputs(Source Limit)"
            && ask("ready 7", inserting: true) == nil && ask("quoted)", inserting: true) == nil
            && ask("   )", inserting: true, cancelled: true) == nil,
            "CMake macro, checked populated-call signature, inert text and cancellation")
        let ambiguousArguments = arguments + "\r\nmacro(findinputs source)\r\nendmacro()"
        let unmatchedClosure = arguments.replacingOccurrences(of: "endfunction(FindInputs)", with: "endfunction(findinputs)")
        let duplicateFormals = arguments.replacingOccurrences(of: "Source Limit", with: "Source Source")
        let earlyCall = "FINDINPUTS (   )\r\n" + arguments
        for draft in [ambiguousArguments, unmatchedClosure, duplicateFormals, earlyCall] {
            try need(ask("   )", in: draft, inserting: true) == nil,
                "CMake insertion refuses ambiguous, incomplete, or later declarations")
        }

        let targets = #"""
        # 🧭 add_library(core.util STATIC)
        add_library(core.util STATIC core.cpp)
        add_library(Components::Core ALIAS core.util)
        add_executable("Main-App" main.cpp)
        add_custom_target(build+assets)
        TARGET_LINK_LIBRARIES("Main-App" PRIVATE
          # Checked direct dependencies
          Components::Core optimized core.util
          "$<TARGET_FILE:core.util>" core.util)
        add_dependencies(Main-App build+assets)
        target_compile_features(core.util PUBLIC cxx_std_20)
        target_sources(core.util PRIVATE build+assets)
        target_sources(core.util${flavor} PRIVATE extra.cpp)
        add_dependencies(Main-App ${other} build+assets)
        set(LIBRARY_NAME core.util)
        message([=[target_sources(core.util PRIVATE input.cpp)]=])
        """#.replacingOccurrences(of: "\n", with: "\r\n")
        let targetSource = targets as NSString
        func followTarget(_ marker: String, skipping prefix: Int = 0, toward direction: EditorDraftReferenceDirection)
            throws -> EditorDraftReferenceResult {
            let position = targetSource.range(of: marker).location
            guard position != NSNotFound else { throw Failure(stage: "CMake target fixture marker") }
            return EditorCMakeSyntax.findReference(in: targets, at: position + prefix, toward: direction,
                                                cancelled: { false })
        }
        guard case .matches("Components::Core", let alias, false) = try followTarget("Components::Core optimized", toward: .target),
              case .matches("core.util", let uses, false) = try followTarget("core.util STATIC core.cpp", toward: .references),
              case .matches("Main-App", let quoted, false) = try followTarget("Main-App build+assets", toward: .target),
              case .matches("build+assets", let dependencies, false) = try followTarget("build+assets)", toward: .references)
        else { throw Failure(stage: "CMake direct target declarations and references") }
        try need(alias.map(\.line) == [3] && uses.map(\.line) == [3, 8, 11, 12]
            && quoted.map(\.line) == [4] && quoted.first?.offset == targetSource.range(of: "Main-App\" main.cpp").location
            && dependencies.map(\.line) == [10] && uses.first?.offset == targetSource.range(of: "core.util)").location,
            "CMake target links honor role and preserve UTF-16 CRLF locations")
        for (marker, prefix) in [("core.util STATIC)", 0), ("TARGET_FILE:core.util", 12), ("core.util${flavor}", 0),
                                 ("${other} build+assets", 9), ("PRIVATE build+assets", 8), ("NAME core.util", 5),
                                 ("core.util PRIVATE input.cpp", 0)] {
            guard case .unavailable = try followTarget(marker, skipping: prefix, toward: .target) else {
                throw Failure(stage: "CMake leaves non-target arguments inert")
            }
        }
        for refusal in ["add_library(core.util STATIC one.cpp)\nadd_library(core.util STATIC two.cpp)\ntarget_sources(core.util)",
                        "add_library(CORE.util STATIC one.cpp)\ntarget_sources(core.util)",
                        "add_library(core.util STATIC one.cpp)\ntarget_sources(\"core.util\"suffix)"] {
            let reference = (refusal as NSString).range(of: "core.util", options: .backwards)
            guard case .unavailable = EditorCMakeSyntax.findReference(in: refusal, at: reference.location, toward: .target,
                cancelled: { false }) else { throw Failure(stage: "CMake refuses ambiguous or differently spelled targets") }
        }
    }

    private static func verifyWebAssemblyTextModel() throws {
        let draft = #"""
        ;; (module $line-comment)
        (module $counter
          (; outside (; (func $inside-comment) ;) outside ;)
          (type $signature (func (param i32)))
          (import "notes 🧭 \"(func $quoted)" "value" (func $imported))
          (func $sum (result i32)
            (i32.const 0x2A))
          (global $threshold f64 (f64.const -0x1.8p+1))
          (data $payload (i32.const 0) "(func $embedded)")
        )
        (assert_invalid (module (func $assertion-only)) "fixture")
        """#.replacingOccurrences(of: "\n", with: "\r\n")
        let lines = EditorLineIndex(draft), source = draft as NSString
        let (syntax, outline) = EditorWebAssemblySyntax.prepare(draft, lines: lines, cancelled: { false })
        guard case .tokens(let tokens) = syntax,
              case .tokens(let context) = TextSyntax.contextTokens(draft, language: .webAssembly)
        else { throw Failure(stage: "WebAssembly did not prepare") }
        let tokenText = tokens.map { (source.substring(with: $0.range), $0.kind) }
        try need(EditorOpeningSupport.key(forFilename: "counts.WAT") == "wat"
            && EditorOpeningSupport.key(forFilename: "counts.wast") == "wast"
            && TextSyntaxLanguage.inferred(extension: "wat") == .webAssembly
            && TextSyntaxLanguage.inferred(extension: "wast") == .webAssembly
            && TextSyntaxLanguage.webAssembly.lineCommentStyle?.prefix == ";;",
            "WebAssembly text and spec scripts open with their own language and line comment")
        try need(outline.availability == .ready
            && outline.entries.map(\.title) == ["$counter", "$signature", "$sum", "$threshold", "$payload"]
            && outline.entries.map(\.line) == [2, 4, 6, 8, 9]
            && outline.entries[2].offset == source.range(of: "$sum").location,
            "Outline skips nested import signatures, comments, strings and test modules and retains CRLF offsets")
        try need(tokenText.contains { $0.0 == "-0x1.8p+1" && $0.1 == .number }
            && tokenText.contains { $0.0 == "i32.const" && $0.1 == .keyword }
            && tokenText.contains { $0.0 == "i32" && $0.1 == .type }
            && tokenText.contains { $0.0.contains("$inside-comment") && $0.1 == .comment }
            && tokenText.contains { $0.0.contains("$quoted") && $0.1 == .string }
            && context.allSatisfy { [.comment, .string, .punctuation].contains($0.kind) },
            "Numbers, instructions, types and opaque nested ranges are distinct")
        let bare = "(func $entry)\n(; unfinished (func $ignored)"
        let bareResult = EditorWebAssemblySyntax.prepare(bare, lines: .init(bare), cancelled: { false })
        let nested = String(repeating: "(;", count: TextSyntax.maximumCommentNesting + 1)
        try need(TextSyntax.color(draft, language: .webAssembly) == syntax
            && EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .webAssembly, lines: lines,
                cancelled: { false }) == outline
            && bareResult.1.availability == .limited && bareResult.1.entries.map(\.title) == ["$entry"]
            && TextSyntax.color(nested, language: .webAssembly) == .plain(.commentNesting)
            && EditorWebAssemblySyntax.prepare(draft, lines: lines, cancelled: { true }).0 == .plain(.cancelled),
            "Shared syntax and Outline agree and preserve partial-document and cancellation limits")
    }

    private static func verifyWGSLModel() throws {
        let draft = #"""
        // 🧭 fn Hidden() {}
        struct Coordinates {
            @location(0) normal: vec3f,
        }
        @group(0) @binding(1)
        var<storage, read> points: array<Coordinates>;
        alias Index = u32;
        const 𐐀 = 0x2au;
        override limit = 1u;
        /* outer /* fn alsoHidden() {} */ still a comment */
        @compute @workgroup_size(4)
        fn π(@builtin(local_invocation_index) i: u32) {
            let half = .5h;
            let value = 0x1.fp-2;
            if i < limit { return; }
        }
        """#.replacingOccurrences(of: "\n", with: "\r\n")
        let lines = EditorLineIndex(draft), source = draft as NSString
        let (syntax, outline) = EditorWGSLSyntax.prepare(draft, lines: lines, cancelled: { false })
        guard case .tokens(let tokens) = syntax, case .tokens(let context) = TextSyntax.contextTokens(draft, language: .wgsl)
        else { throw Failure(stage: "WGSL did not prepare") }
        let tokenText = tokens.map { (source.substring(with: $0.range), $0.kind) }
        try need(EditorOpeningSupport.key(forFilename: "compute.WGSL") == "wgsl"
            && TextSyntaxLanguage.inferred(extension: "wgsl") == .wgsl && TextSyntaxLanguage.wgsl.lineCommentStyle?.prefix == "//",
            "WGSL files open in the native shader editor mode")
        try need(outline.availability == .ready
            && outline.entries.map(\.title) == ["Coordinates", "points", "Index", "𐐀", "limit", "π"]
            && outline.entries.map(\.line) == [2, 6, 7, 8, 9, 12]
            && outline.entries[3].offset == source.range(of: "𐐀").location
            && outline.scopes.map(\.entry.title) == ["Coordinates", "π"],
            "WGSL Outline admits only module declarations and preserves UTF-16 offsets and complete bodies")
        try need(tokenText.contains { $0 == ("@workgroup_size", .property) }
            && tokenText.contains { $0 == ("vec3f", .type) }
            && tokenText.contains { $0 == ("0x2au", .number) }
            && tokenText.contains { $0 == ("0x1.fp-2", .number) }
            && tokenText.contains { $0 == (".5h", .number) }
            && context.contains { $0.kind == .comment && source.substring(with: $0.range).contains("alsoHidden") }
            && context.allSatisfy { $0.kind == .comment || $0.kind == .punctuation },
            "Shader attributes, types, numbers and nested comments have checked lexical ranges")
        let incomplete = "fn current() {\r\n/* still editing"
        let interrupted = EditorWGSLSyntax.prepare(incomplete, lines: .init(incomplete), cancelled: { false })
        let nested = String(repeating: "/*", count: TextSyntax.maximumCommentNesting + 1)
        try need(TextSyntax.color(draft, language: .wgsl) == syntax
            && EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .wgsl, lines: lines, cancelled: { false }) == outline
            && interrupted.1.availability == .limited && interrupted.1.entries.map(\.title) == ["current"] && interrupted.1.scopes.isEmpty
            && TextSyntax.color(nested, language: .wgsl) == .plain(.commentNesting)
            && EditorWGSLSyntax.prepare(draft, lines: lines, cancelled: { true }).0 == .plain(.cancelled),
            "Direct and opened-editor models agree with partial document and cancellation bounds")
        try verifyWGSLCallParameters()
    }

    private static func verifyWGSLCallParameters() throws {
        let source = """
        fn blend(input: array<vec4f, 2>, scale: f32,) -> vec4f {
            return input[0] * scale;
        }
        fn pick(flag: bool, amount: f32) -> f32 {
            return select(0.0, amount, flag);
        }
        fn π(radius: f32) -> f32 {
            return radius * radius;
        }
        @compute @workgroup_size(8)
        fn main() {
            let values = array<vec4f, 2>(vec4f(0.0), vec4f(1.0));
            let scaled = blend(values, 7.25);
            let other = blend(array<vec4f, 2>(), 8.25);
            let condition = pick(1u < 2u, 9.25);
            let area = π /* a nested /* comment */ before the call */ (3.25);
            // blend(values, 4.25)
        }
        """
        func query(_ text: String, at needle: String, inserting: Bool = false, cancelled: Bool = false)
            -> EditorCallParameterQuery.Result? {
            let (syntax, outline) = EditorWGSLSyntax.prepare(text, lines: .init(text), cancelled: { false })
            let offset = (text as NSString).range(of: needle).location
            guard case .tokens(let tokens) = syntax, offset != NSNotFound else { return nil }
            let subject = EditorCallParameterQuery(text: text, tokens: tokens, outline: outline, language: .wgsl, caret: offset)
            return subject.matches(includeArgumentTemplates: inserting, cancelled: { cancelled })
        }
        let simple = query(source, at: "7.25")
        try need(simple?.argument == 2
            && simple?.candidates.first?.signature == "blend(input: array<vec4f, 2>, scale: f32,)"
            && simple?.candidates.first?.parameter == "scale: f32",
            "WGSL declaration templates keep internal commas within one parameter")
        for needle in ["8.25", "9.25"] {
            let candidate = query(source, at: needle)
            try need(candidate?.candidates.count == 1 && candidate?.argument == nil && candidate?.candidates.first?.parameter == nil,
                "Angles inside a call keep the signature without guessing the active argument")
        }
        let unicode = query(source, at: "3.25")
        try need(unicode?.name == "π" && unicode?.candidates.first?.parameter == "radius: f32",
            "A Unicode helper name remains bound across a comment")
        let shadow = source.replacingOccurrences(of: "let scaled =", with: "let blend = 1; let scaled =")
        let duplicate = source + "\nfn blend() {}"
        try need(query(shadow, at: "7.25") == nil && query(duplicate, at: "7.25") == nil
            && query(source, at: "4.25") == nil && query(source, at: "8)") == nil
            && query(source, at: "7.25", inserting: true) == nil && query(source, at: "7.25", cancelled: true) == nil,
            "WGSL suppresses ambiguous, comment, attribute, insertion and cancelled requests")
    }

    private static func verifyTclModel() throws {
        let draft = #"""
        # 🧭 proc hidden {} {} \
        proc continuedComment {} {}
        set label #literal; proc outer {} {
            puts "proc inString {} {} [list {]}]"
            set literal {proc inBraces {} {}}
            return $value
        }
        namespace eval ::Demo {
            proc π {value {size 42}} \
                {
                    # procedure comment
                    return [list $value $table(a[format %s item])]
                }
            namespace eval Nested {proc {résumé} {} {return 10}}
        }
        set expanded {*}{proc inExpansion {} {}}
        proc $name {} {}
        proc extraArgument {} {return 2} extra
        proc final {} {}
        """#.replacingOccurrences(of: "\n", with: "\r\n")
        let lines = EditorLineIndex(draft), source = draft as NSString
        let (syntax, outline) = EditorTclSyntax.prepare(draft, lines: lines, cancelled: { false })
        guard case .tokens(let tokens) = syntax, case .tokens(let context) = TextSyntax.contextTokens(draft, language: .tcl)
        else { throw Failure(stage: "Tcl did not prepare") }
        let tokenText = tokens.map { (source.substring(with: $0.range), $0.kind) }
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "script.TCL") == .tcl
            && EditorOpeningSupport.recommendedTarget(for: "tcl") == .traverse,
            "Tcl is admitted through the ordinary native editor and bounded Preview text classification")
        try need(outline.availability == .ready
            && outline.entries.map(\.title) == ["outer", "::Demo", "π", "Nested", "résumé", "final"]
            && outline.entries.map(\.depth) == [0, 0, 1, 1, 2, 0]
            && outline.entries.map(\.line) == [3, 8, 9, 14, 14, 19]
            && outline.entries[2].offset == source.range(of: "π").location
            && outline.entries.map(\.title) == outline.scopes.map(\.entry.title),
            "Tcl Outline preserves exact positions and lists written procedures in literal namespace bodies")
        try need(tokenText.contains { $0.1 == .comment && $0.0.contains("continuedComment") }
            && tokenText.contains { $0 == ("# procedure comment", .comment) }
            && !tokenText.contains { $0 == ("#literal", .comment) }
            && tokenText.contains { $0 == ("$table(a[format %s item])", .property) }
            && tokenText.contains { $0 == ("\"proc inString {} {} [list {]}]\"", .string) }
            && tokenText.contains { $0 == ("10", .number) }
            && zip(tokens, tokens.dropFirst()).allSatisfy { NSMaxRange($0.0.range) <= $0.1.range.location }
            && context.allSatisfy { $0.kind == .comment || $0.kind == .string || $0.kind == .punctuation },
            "Tcl styles command-start comments, literals and substitutions with ordered disjoint ranges")
        let partial = "proc ready {} {}\r\nnamespace eval Pending {\r\n"
        let limited = EditorTclSyntax.prepare(partial, lines: .init(partial), cancelled: { false })
        let deep = "set command " + String(repeating: "[", count: 13) + String(repeating: "]", count: 13)
        try need(TextSyntax.color(draft, language: .tcl) == syntax
            && EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .tcl, lines: lines, cancelled: { false }) == outline
            && limited.1.availability == .limited && limited.1.entries.map(\.title) == ["ready"]
            && TextSyntax.color(deep, language: .tcl) == .plain(.stringNesting)
            && EditorTclSyntax.prepare(draft, lines: lines, cancelled: { true }).0 == .plain(.cancelled),
            "Tcl uses the same lexical model for direct and opened drafts, including incomplete and bounded input")
    }

    private static func verifySystemVerilogModel() throws {
        let draft = #"""
        `timescale 1ns/1ps
        `define SHOW(name) \
            module inMacro; endmodule
        /* 🧭 module inComment; endmodule */
        package math;
            class Tool;
                extern function void present();
                function automatic int add(input int a, b);
                    $display("module inString; endmodule");
                    return a + b;
                endfunction
            endclass
        endpackage
        (* label = "endmodule" *)
        module \pulse.name (input wire clk);
            logic [7:0] value = 8'hF0;
            task reset();
                value = '0;
            endtask
        endmodule : \pulse.name
        """#.replacingOccurrences(of: "\n", with: "\r\n")
        let lines = EditorLineIndex(draft), source = draft as NSString
        let (syntax, outline) = EditorSystemVerilogSyntax.prepare(draft, lines: lines, cancelled: { false })
        guard case .tokens(let tokens) = syntax,
              case .tokens(let context) = TextSyntax.contextTokens(draft, language: .systemVerilog)
        else { throw Failure(stage: "SystemVerilog did not prepare") }
        let tokenText = tokens.map { (source.substring(with: $0.range), $0.kind) }
        try need(["v", "vh", "sv", "svh"].allSatisfy {
            EditorOpeningSupport.inlineSourceLanguage(forFilename: "pulse.\($0.uppercased())") == .systemVerilog
                && EditorOpeningSupport.recommendedTarget(for: $0) == .traverse
        } && TextSyntaxLanguage.systemVerilog.lineCommentStyle == .slash,
            "Verilog source and headers open in the ordinary editor and bounded text Preview")
        try need(outline.availability == .ready
            && outline.entries.map(\.title) == ["math", "Tool", "present", "add", #"\pulse.name"#, "reset"]
            && outline.entries.map(\.depth) == [0, 1, 2, 2, 0, 1]
            && outline.entries[3].offset == source.range(of: "add(").location
            && outline.entries[3].parametersOffset == source.range(of: "add(").location + 3
            && Set(outline.scopes.map(\.entry.title)) == ["math", "Tool", "add", #"\pulse.name"#, "reset"],
            "SystemVerilog lists written nested declarations and folds only declarations with bodies")
        try need(tokenText.contains { $0.1 == .property && $0.0.contains("module inMacro") }
            && tokenText.contains { $0 == ("/* 🧭 module inComment; endmodule */", .comment) }
            && tokenText.contains { $0 == ("\"module inString; endmodule\"", .string) }
            && tokenText.contains { $0 == ("8'hF0", .number) } && tokenText.contains { $0 == ("'0", .number) }
            && tokenText.contains { $0 == ("$display", .function) }
            && zip(tokens, tokens.dropFirst()).allSatisfy { NSMaxRange($0.0.range) <= $0.1.range.location }
            && context.allSatisfy { $0.kind == .string || $0.kind == .comment || $0.kind == .punctuation },
            "SystemVerilog lexical spans skip written examples and style hardware literals without overlap")
        let partial = "module open;\nfunction Result `NAME();\n"
        let limited = EditorSystemVerilogSyntax.prepare(partial, lines: .init(partial), cancelled: { false })
        try need(TextSyntax.color(draft, language: .systemVerilog) == syntax
            && EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .systemVerilog,
                lines: lines, cancelled: { false }) == outline
            && limited.1.availability == .limited && limited.1.entries.map(\.title) == ["open"]
            && EditorSystemVerilogSyntax.prepare(draft, lines: lines, cancelled: { true }).0 == .plain(.cancelled),
            "SystemVerilog withholds incomplete or macro-generated names and honours cancellation")
    }

    private static func verifyVHDLModel() throws {
        let draft = #"""
        -- 🧭 entity InComment is
        ENTITY Pulse IS
        end entity Pulse;
        /* architecture Hidden of Pulse is */
        package Math is
            function Scale(amount : integer) return integer;
            procedure Reset;
        end package Math;
        package BODY Math is
        end package body Math;
        Architecture RTL of Pulse is
            signal ready : std_logic := std_logic'('1');
        begin
            u : entity work.Pulse(RTL);
            report "hello ""entity InString is""";
        end architecture RTL;
        configuration \Test Bench\ of Pulse is
        end configuration;
        """#.replacingOccurrences(of: "\n", with: "\r\n")
        let lines = EditorLineIndex(draft), source = draft as NSString
        let (syntax, outline) = EditorVHDLSyntax.prepare(draft, lines: lines, cancelled: { false })
        guard case .tokens(let tokens) = syntax, case .tokens(let context) = TextSyntax.contextTokens(draft, language: .vhdl)
        else { throw Failure(stage: "VHDL did not prepare") }
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "pulse.VHDL") == .vhdl
            && EditorOpeningSupport.recommendedTarget(for: "vhdl") == .traverse
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "disk.vhd") == nil
            && TextSyntaxLanguage.vhdl.lineCommentStyle == .dash,
            "Only the unambiguous VHDL extension opens as a native draft")
        try need(outline.availability == .ready
            && outline.entries.map(\.title) == ["Pulse", "Math", "Scale", "Reset", "Math (body)", "RTL", #"\Test Bench\"#]
            && outline.entries.map(\.line) == [2, 5, 6, 7, 9, 11, 17]
            && outline.entries[2].kind == .function && outline.entries[6].kind == .type
            && outline.entries[6].offset == source.range(of: #"\Test Bench\"#).location,
            "VHDL locates design units and subprograms using exact UTF-16 offsets across CRLF")
        let values = tokens.map { (source.substring(with: $0.range), $0.kind) }
        try need(values.contains { $0 == ("ENTITY", .keyword) }
            && values.contains { $0 == ("std_logic", .type) }
            && values.contains { $0 == ("'1'", .string) }
            && values.contains { $0 == ("/* architecture Hidden of Pulse is */", .comment) }
            && values.filter { $0.1 == .string }.count == 2
            && context.allSatisfy { [.comment, .string, .punctuation].contains($0.kind) }
            && zip(tokens, tokens.dropFirst()).allSatisfy { NSMaxRange($0.0.range) <= $0.1.range.location },
            "The VHDL lexical model skips comments and doubled quotes and distinguishes qualification from a character")
        let partial = "entity Complete is\nend Complete;\n/* entity Pending is"
        let unfinished = EditorVHDLSyntax.prepare(partial, lines: .init(partial), cancelled: { false })
        try need(TextSyntax.color(draft, language: .vhdl) == syntax
            && EditorDocumentOutline.prepare(text: draft, syntax: syntax, language: .vhdl, lines: lines, cancelled: { false }) == outline
            && unfinished.1.availability == .limited && unfinished.1.entries.map(\.title) == ["Complete"]
            && EditorVHDLSyntax.prepare(draft, lines: lines, cancelled: { true }).0 == .plain(.cancelled),
            "The VHDL outline shares the editor source pass and keeps incomplete comments out")
        let more = draft + "\r\n" + #"""
        -- scale is not a program reference
        procedure Dead;
        procedure E2;
        procedure X;
        use work.MATH.all;
        result <= sCaLe(2);
        value <= 16#DEAD#E2;
        value <= X"DEAD";
        use work.\Test Bench\;
        use work.\test bench\;
        """#
        let spelling = more as NSString
        func lookup(_ needle: String, offset: Int = 1, backwards: Bool = false) -> EditorDraftReferenceResult {
            let token = spelling.range(of: needle, options: backwards ? .backwards : [])
            return EditorVHDLSyntax.declaration(in: more, at: token.location + offset, cancelled: { false })
        }
        guard case .matches(let basic, let matches, false) = lookup("sCaLe(2)"),
              case .matches(_, let ambiguous, false) = lookup("MATH.all"),
              case .matches(_, let extended, false) = lookup(#"\Test Bench\;"#, backwards: true) else {
            throw Failure(stage: "Find checked VHDL names in the current draft")
        }
        try need(basic == "sCaLe" && matches.map(\.line) == [6] && ambiguous.map(\.line) == [5, 9] && extended.map(\.line) == [17],
            "VHDL matches names case-insensitively and extended identifiers literally")
        for result in [lookup("scale is"), lookup("16#DEAD#E2", offset: 5), lookup("16#DEAD#E2", offset: 9),
                       lookup("X\"DEAD", offset: 0), lookup(#"\test bench\;"#)] {
            guard case .unavailable = result else { throw Failure(stage: "Exclude comments, literals and mismatched extended names") }
        }
    }

    private static func verifyWindowsBatchSyntaxModel() throws {
        let draft = #"""
        @ECHO off
        REM :not-a-label
        :set-up
        set TITLE=Demo
        echo %TITLE% %1 %~dp0 %%A !LATER! "a & b" ^&
        echo part ^
        :continued-text
        :: :not-a-label
        call :work
        :work
        exit /b
        :bad=name
        """#.replacingOccurrences(of: "\n", with: "\r\n")
        let lines = EditorLineIndex(draft), source = draft as NSString
        let (syntax, outline) = EditorWindowsBatchSyntax.prepare(draft, lines: lines, cancelled: { false })
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "Windows Batch syntax did not prepare") }
        let tokenText = tokens.map { (source.substring(with: $0.range), $0.kind) }
        try need(EditorOpeningSupport.key(forFilename: "launch.CMD") == "cmd"
            && EditorOpeningSupport.key(forFilename: "copy.bat") == "bat"
            && TextSyntaxLanguage.inferred(extension: "cmd") == .windowsBatch
            && TextSyntaxLanguage.inferred(extension: "bat") == .windowsBatch,
            "Windows command files enter the editor with the Batch language")
        try need(outline.availability == .ready && outline.entries.map(\.title) == ["set-up", "work"]
            && outline.entries.map(\.line) == [3, 10]
            && outline.entries.last?.offset == source.range(of: ":work\r\nexit").location,
            "Labels retain their exact CRLF locations and omit continued text")
        try need(Set(tokenText.filter { $0.1 == .property }.map(\.0)) == ["%TITLE%", "%1", "%~dp0", "%%A", "!LATER!"]
            && tokenText.contains { $0.0 == "ECHO" && $0.1 == .keyword }
            && tokenText.contains { $0.0 == "REM :not-a-label" && $0.1 == .comment }
            && tokenText.contains { $0.0 == "\"a & b\"" && $0.1 == .string }
            && tokenText.contains { $0.0 == "^&" && $0.1 == .punctuation },
            "Batch arguments, variables, comment, string and escape are distinct ranges")
        try need(TextSyntax.color(draft, language: .windowsBatch) == syntax
            && EditorWindowsBatchSyntax.prepare(draft, lines: lines, cancelled: { true }).0 == .plain(.cancelled),
            "Standalone coloring matches prepared tokens and a cancelled draft publishes no outline")
    }

    private static func verifyNinjaSyntaxModel() throws {
        let draft = """
        # A generated Ninja file with a literal $
        rule cc
          command = clang $in -o ${out} $$
        pool io
          depth = 2
        build files/out$:binary: cc one.c
        message = continued $
        build hidden: phony
        build visible$ file: phony
        include ignored.ninja
        """.replacingOccurrences(of: "\n", with: "\r\n")
        let lines = EditorLineIndex(draft), source = draft as NSString
        let (syntax, outline) = EditorNinjaSyntax.prepare(draft, lines: lines, cancelled: { false })
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "Ninja syntax did not prepare") }
        let tokenText = tokens.map { (source.substring(with: $0.range), $0.kind) }
        try need(EditorOpeningSupport.key(forFilename: "build.NINJA") == "ninja"
            && TextSyntaxLanguage.inferred(extension: "ninja") == .ninja,
            "Ninja opens with its own syntax and draft map")
        try need(outline.availability == .ready && outline.entries.map(\.title) == ["cc", "io", "files/out$:binary", "visible$ file"]
            && outline.entries.map(\.line) == [2, 4, 6, 9]
            && outline.entries.last?.offset == source.range(of: "visible$ file").location,
            "Ninja Outline binds the written rule, pool and target names without treating a continuation as a declaration")
        try need(tokenText.contains { $0.0 == "$in" && $0.1 == .property }
            && tokenText.contains { $0.0 == "${out}" && $0.1 == .property }
            && tokenText.contains { $0.0 == "$:" && $0.1 == .punctuation }
            && tokenText.contains { $0.0 == "$$" && $0.1 == .punctuation },
            "Ninja variables and escapes are distinct from a command body")
        try need(EditorNinjaSyntax.prepare(draft, lines: lines, cancelled: { true }).0 == .plain(.cancelled),
            "A cancelled Ninja draft publishes no outline")

        let references = """
        # 🧭 build comment: compile
        rule compile
          command = echo "build recipe: compile"
        pool compile
          depth = 2
        build file$:object: compile first.c
        build out | extra: compile second.c
        value = continued $
        build continuation: compile
        build alias: phony
        build computed: compile$variant
        build other: included
        include ignored.ninja
        """.replacingOccurrences(of: "\n", with: "\r\n")
        let referenceSource = references as NSString
        func offset(of text: String, skipping writtenPrefix: Int) throws -> Int {
            let range = referenceSource.range(of: text)
            try need(range.location != NSNotFound, "The Ninja reference fixture was incomplete")
            return range.location + writtenPrefix
        }
        let definition = try offset(of: "rule compile", skipping: 5)
        let firstUse = try offset(of: ": compile first.c", skipping: 2)
        let secondUse = try offset(of: ": compile second.c", skipping: 2)
        let go = EditorNinjaSyntax.findRule(in: references, at: firstUse, toward: .target, cancelled: { false })
        guard case .matches("compile", let declarations, false) = go else { throw Failure(stage: "Missing the Ninja rule declaration") }
        try need(declarations.map(\.offset) == [definition] && declarations.map(\.line) == [2],
            "Ninja resolves the literal rule after an escaped output colon using exact offsets")
        for caret in [definition, secondUse] {
            let uses = EditorNinjaSyntax.findRule(in: references, at: caret, toward: .references, cancelled: { false })
            guard case .matches("compile", let rows, false) = uses else { throw Failure(stage: "Missing the Ninja rule uses") }
            try need(rows.map(\.offset) == [firstUse, secondUse] && rows.map(\.line) == [6, 7],
                "Only literal build statements in the current Ninja draft use the rule")
        }
        for (written, prefix) in [(": phony", 2), (": compile$variant", 2), (": included", 2),
                                  ("continuation: compile", 14), ("comment: compile", 9), ("recipe: compile", 8), ("pool compile", 5)] {
            let caret = try offset(of: written, skipping: prefix)
            guard case .unavailable = EditorNinjaSyntax.findRule(in: references, at: caret, toward: .references, cancelled: { false })
            else { throw Failure(stage: "An unchecked Ninja name acquired a destination") }
        }
        let ambiguous = references + "\r\nrule compile\r\n  command = another"
        guard case .unavailable = EditorNinjaSyntax.findRule(in: ambiguous, at: firstUse, toward: .target, cancelled: { false }),
              case .unavailable = EditorNinjaSyntax.findRule(in: references, at: firstUse, toward: .target, cancelled: { true })
        else { throw Failure(stage: "Ambiguous or cancelled Ninja navigation offered a jump") }
    }

    private static func verifyMesonSyntaxModel() throws {
        let template = #"""
        # 🧭 test('ignored', file)
        project('Local 🧭', 'c')
        example = executable(
          # currently generated
          'viewer',
          ['main.c'],
          install: true,
        )
        helper.executable('method', 'unlisted.c')
        ignored = '''
          shared_library('string', 'unlisted.c')
        '''
        hidden = custom_target(f'@target@', output: 'files')
        different = library('one' + name, 'more.c')
        test('smoke', example)
        option('logging', type: 'boolean', value: false)
        subdir('source')
        byte = 0x1a
        payload = 'leave \'signs\' here'
        """#
        let names = ["Local 🧭", "viewer", "smoke", "logging", "source"]
        for newline in ["\n", "\r\n"] {
            let text = template.replacingOccurrences(of: "\n", with: newline)
            let source = text as NSString, lines = EditorLineIndex(text)
            let syntax = TextSyntax.color(text, language: .meson)
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "Meson lexical model") }
            let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .meson, lines: lines,
                cancelled: { false })
            try need(outline.availability == .ready && outline.entries.map(\.title) == names
                && outline.entries.map(\.line) == [2, 3, 15, 16, 17], "meson-literal-declarations-only")
            let entry = outline.entries[1]
            try need(entry.offset == source.range(of: "executable").location
                && entry.valueRange?.lowerBound == source.range(of: "viewer").location,
                "meson-exact-source-and-name-offsets")
            let opener = NSMaxRange(source.range(of: "executable"))
            let close = source.range(of: newline + ")").location + newline.utf16.count
            try need(EditorBracketNavigation.matching.plan(text: text, selection: .init(location: opener, length: 1), language: .meson)
                == .select(.init(location: close, length: 0)), "meson-balanced-multiline-call")
            try need(Set(EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: text).byLine.keys) == [3]
                && tokens.contains { $0.kind == .number && source.substring(with: $0.range) == "0x1a" }
                && tokens.contains { $0.kind == .string && source.substring(with: $0.range) == "f'@target@'" }
                && tokens.contains { $0.kind == .property && source.substring(with: $0.range) == "install" },
                "meson-fold-and-lexical-boundaries")
        }
        let draft = try TextDocumentValue.original(Data(template.utf8))
        let request = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: UUID(), text: draft.text,
            format: draft.format, language: .meson, options: .init(documentPreview: .meson))
        guard case .presentation(let prepared) = EditorPreparationOwner.prepare(request, .init()),
              let preview = prepared.documentPreview, case .document(let rows) = preview.value else {
            throw Failure(stage: "Meson Structure preparation")
        }
        try need(rows.map { $0.spans.map(\.text) } == names.map { [$0] }
            && rows[1].sourceOffset == prepared.outline.entries[1].offset && prepared.value.encoded == draft.encoded,
            "meson-structure-links-to-exact-draft")
        let unfinished = "project('Core', 'c')\nshared_library('incomplete'"
        let partial = EditorDocumentOutline.prepare(text: unfinished, syntax: TextSyntax.color(unfinished, language: .meson),
            language: .meson, lines: .init(unfinished), cancelled: { false })
        try need(partial.availability == .limited && partial.entries.map(\.title) == ["Core"]
            && EditorDocumentPreview.prepare(template, format: .meson, cancelled: { true }) == nil
            && TextSyntax.color(template, language: .meson, cancelled: { true }) == .plain(.cancelled),
            "meson-incomplete-and-cancelled-drafts")
        try need(["meson.build", "meson.options", "meson_options.txt"].allSatisfy {
            EditorOpeningSupport.syntax(forFilename: $0) == .meson && EditorOpeningSupport.inlineSourceLanguage(forFilename: $0) == .meson
        } && TextSyntaxLanguage.meson.lineCommentStyle == .hash, "meson-named-file-admission")
    }

    private static func verifyKDLSyntaxModel() throws {
        let template = ##"""
        /- kdl-version 2
        /* draft /* nested */ { unused } */
        (app) workspace mode=#true cpu=(unit)0xFF \ // keep the same node
        {
          selected title=#"raw { brace; }"#
          /- /* disabled */ ignored label=1 { unused; }
          /-
            hidden
          kept /- disabled=0 /- {
            unused
          } {
            "🧭 node" +1_000.2e-1
            payload #"""
              inert {
              fake node;
              """#
          }
        }
        "last title"; tail
        """##
        let names = ["workspace", "selected", "kept", "🧭 node", "payload", "last title", "tail"]
        for newline in ["\n", "\r\n"] {
            let text = template.replacingOccurrences(of: "\n", with: newline)
            let source = text as NSString, lines = EditorLineIndex(text)
            let syntax = TextSyntax.color(text, language: .kdl)
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "KDL lexical model") }
            let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .kdl, lines: lines, cancelled: { false })
            try need(outline.availability == .ready && outline.entries.map(\.title) == names
                && outline.entries.map(\.depth) == [0, 1, 1, 2, 2, 0, 0]
                && outline.entries[3].offset == source.range(of: "🧭 node").location,
                "kdl-active-nodes-only-and-exact-title-offsets")
            let open = source.range(of: newline + "{" + newline).location + newline.utf16.count
            let close = source.range(of: newline + "}" + newline).location + newline.utf16.count
            try need(EditorBracketNavigation.matching.plan(text: text, selection: .init(location: open, length: 1), language: .kdl)
                == .select(.init(location: close, length: 0)) && outline.scopes.map(\.entry.title) == ["workspace", "kept"],
                "kdl-matched-child-blocks-ignore-opaque-source")
            func has(_ kind: TextSyntaxToken.Kind, _ value: String) -> Bool {
                tokens.contains { $0.kind == kind && source.substring(with: $0.range) == value }
            }
            try need(has(.property, "mode") && has(.literal, "#true") && has(.type, "unit")
                && has(.number, "0xFF") && has(.number, "+1_000.2e-1") && has(.string, ##"#"raw { brace; }"#"##),
                "kdl-number-literal-type-property-and-raw-string-boundaries")
        }
        let value = try TextDocumentValue.original(Data(template.utf8))
        let request = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: UUID(), text: value.text,
            format: value.format, language: .kdl, options: .init(documentPreview: .kdl))
        guard case .presentation(let prepared) = EditorPreparationOwner.prepare(request, .init()),
              let preview = prepared.documentPreview, case .document(let rows) = preview.value else {
            throw Failure(stage: "KDL Structure preparation")
        }
        try need(rows.map { $0.spans.map(\.text) } == names.map { [$0] }
            && rows[3].sourceOffset == prepared.outline.entries[3].offset && prepared.value.encoded == value.encoded,
            "kdl-structure-preserves-the-exact-draft")
        let unfinished = "workspace {\n  visible name=1\n  /-"
        let partial = EditorKDLSyntax.prepare(unfinished, lines: .init(unfinished), cancelled: { false }).1
        let overDepth = String(repeating: "node { ", count: 129)
        try need(partial.availability == .limited && partial.entries.map(\.title) == ["workspace", "visible"]
            && partial.scopes.isEmpty && TextSyntax.color(overDepth, language: .kdl) == .plain(.stringNesting)
            && TextSyntax.color(template, language: .kdl, cancelled: { true }) == .plain(.cancelled),
            "kdl-incomplete-input-depth-and-cancellation")
        try need(EditorOpeningSupport.syntax(forFilename: "layout.KDL") == .kdl
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "layout.kdl") == .kdl
            && TextSyntaxLanguage.kdl.lineCommentStyle == .slash, "kdl-filename-admission")
    }

    private static func verifyTaskfileNavigationModel() throws {
        let template = """
        ---
        version: '3.2.0'
        vars:
          task: neither
        tasks:
          'build:app':
            desc: Compile café 🚀
            cmds:
              - echo ordinary shell text
          verify:
            deps: ['build:app']
            cmds:
              - echo build:app
              - task: 'build:app'
              - |
                task: build:app
          package:
            deps:
              - build:app
              - task: verify
            cmds:
              - task: missing
        ...
        """
        let draft = template.replacingOccurrences(of: "\n", with: "\r\n")
        let source = draft as NSString
        guard let model = EditorTaskfileNavigation.read(draft, cancelled: { false }),
              let definition = model.definitions.first else { throw Failure(stage: "Taskfile report") }
        try need(model.definitions.map(\.name.text) == ["build:app", "verify", "package"]
            && definition.summary == "Compile café 🚀" && definition.name.line == 6
            && source.substring(with: definition.name.range) == "build:app"
            && model.calls.map(\.text) == ["build:app", "build:app", "build:app", "verify", "missing"],
            "taskfile-recognized-structure-and-exact-utf16-excerpts")
        let references = model.calls.filter { $0.text == "build:app" }
        guard let firstCall = references.first, let missing = model.calls.last,
              case .matches(let name, let target, false) = EditorTaskfileNavigation.find(in: draft,
                at: firstCall.range.location + 1, toward: .target, cancelled: { false }),
              case .matches(_, let callers, false) = EditorTaskfileNavigation.find(in: draft,
                at: definition.name.range.location, toward: .references, cancelled: { false }),
              case .unavailable = EditorTaskfileNavigation.find(in: draft,
                at: missing.range.location, toward: .target, cancelled: { false }) else {
            throw Failure(stage: "Taskfile reference targets")
        }
        try need(name == "build:app" && target.map(\.offset) == [definition.name.range.location]
            && callers.map(\.offset) == references.map(\.range.location)
            && model.callCount(for: "build:app") == 3, "taskfile-jump-and-distinct-call-sites")
        let duplicate = "version: '3'\ntasks:\n  build: {}\n  build: {}\n  check:\n    deps: [build]\n"
        guard let ambiguous = EditorTaskfileNavigation.read(duplicate, cancelled: { false }),
              let use = ambiguous.calls.first,
              case .unavailable = EditorTaskfileNavigation.find(in: duplicate, at: use.range.location,
                toward: .target, cancelled: { false }) else { throw Failure(stage: "Taskfile ambiguous definition") }
        try need(EditorTaskfileNavigation.supports(filename: "Taskfile.dist.yaml")
            && !EditorTaskfileNavigation.supports(filename: "tasks.yaml")
            && EditorTaskfileNavigation.read(template + "\n---\nversion: 3\ntasks:\n  newer: {}", cancelled: { false }) == nil
            && EditorTaskfileNavigation.read(template, cancelled: { true }) == nil,
            "taskfile-filename-document-and-cancellation-boundary")
    }

    private static func verifyWorkflowJobNavigationModel() throws {
        let draft = """
        ---
        name: Build café 🚀
        jobs:
          'build-api':
            runs-on: macos-latest
          verify:
            needs: [build-api, 'lint']
            strategy:
              matrix:
                needs: build-api
            steps:
              - run: |
                  needs: build-api
          publish:
            needs:
              - 'build-api'
          docs:
            needs: build-api
          other:
            needs: *build-api
          lint:
            runs-on: ubuntu-latest
        ...
        """.replacingOccurrences(of: "\n", with: "\r\n")
        let source = draft as NSString
        let definition = source.range(of: "'build-api':").location + 1
        let flow = source.range(of: "[build-api,").location + 1
        let sequence = source.range(of: "- 'build-api'").location + 3
        let scalar = source.range(of: "needs: build-api\r\n  other:").location + "needs: ".utf16.count
        let nested = source.range(of: "needs: build-api").location + "needs: ".utf16.count
        func find(_ text: String, at caret: Int, toward direction: EditorDraftReferenceDirection) -> EditorDraftReferenceResult {
            EditorYAMLDependencyNavigation.workflow.find(in: text, at: caret, toward: direction, cancelled: { false })
        }
        let dependentResult = find(draft, at: definition, toward: .references)
        guard case .matches("build-api", let callers, false) = dependentResult else {
            throw Failure(stage: "Workflow dependents: \(dependentResult)")
        }
        let targetResult = find(draft, at: flow, toward: .target)
        guard case .matches("build-api", let target, false) = targetResult else {
            throw Failure(stage: "Workflow job target: \(targetResult)")
        }
        guard case .unavailable = find(draft, at: nested, toward: .target) else {
            throw Failure(stage: "Workflow nested needs must be excluded")
        }
        try need(target.map(\.offset) == [definition] && callers.map(\.offset) == [flow, sequence, scalar],
            "workflow-job-navigation-literal-dependencies-and-utf16-ranges")
        let duplicate = "jobs:\n  build: {}\n  'build': {}\n  check:\n    needs: build\n"
        let duplicateOffset = (duplicate as NSString).range(of: "build", options: .backwards).location
        let outsideWorkflow = URL(fileURLWithPath: "/Generated/jobs.yaml")
        let workflow = URL(fileURLWithPath: "/Generated/.github/workflows/checks.yml")
        guard case .unavailable = find(duplicate, at: duplicateOffset, toward: .target),
              case .unavailable = find(draft + "\r\n---\r\njobs:\r\n  second: {}", at: flow, toward: .target),
              case .unavailable = EditorYAMLDependencyNavigation.workflow.find(in: draft, at: flow, toward: .target, cancelled: { true })
        else { throw Failure(stage: "Workflow job navigation refusal") }
        try need(EditorLocationContext.local(workflow).isWorkflowFile && !EditorLocationContext.local(outsideWorkflow).isWorkflowFile
            && !EditorLocationContext.archive(workflow, member: "jobs.yaml").isWorkflowFile,
            "workflow-job-navigation-local-workflow-file-only")
    }

    private static func verifyComposeServiceNavigationModel() throws {
        let draft = #"""
        ---
        name: Sample café 🚀
        services:
          '1.api': {}
          cache: {}
          web:
            depends_on: [1.api, 'cache']
          worker:
            depends_on:
              - '1.api'
          gateway:
            depends_on:
              "1.api":
                condition: service_healthy
              cache: { condition: service_started }
            labels:
              depends_on: [1.api]
            command: |
              depends_on: [1.api]
          aliased:
            depends_on: *externals
          scalar:
            depends_on: 1.api
        ...
        """#.replacingOccurrences(of: "\n", with: "\r\n")
        let source = draft as NSString
        let declaration = source.range(of: "'1.api':").location + 1
        let flow = source.range(of: "[1.api,").location + 1
        let sequence = source.range(of: "- '1.api'").location + 3
        let mapping = source.range(of: "\"1.api\":").location + 1
        let nested = source.range(of: "[1.api]").location + 1
        let blockText = source.range(of: "[1.api]", options: .backwards).location + 1
        let scalar = source.range(of: "1.api", options: .backwards).location
        func find(_ text: String, at caret: Int, toward direction: EditorDraftReferenceDirection) -> EditorDraftReferenceResult {
            EditorYAMLDependencyNavigation.compose.find(in: text, at: caret, toward: direction, cancelled: { false })
        }
        for location in [flow, sequence, mapping] {
            guard case .matches("1.api", let definition, false) = find(draft, at: location, toward: .target) else {
                throw Failure(stage: "Compose dependency did not resolve its literal service")
            }
            try need(definition.map(\.offset) == [declaration], "compose-dependency-keeps-utf16-offset")
        }
        guard case .matches("1.api", let references, false) = find(draft, at: declaration, toward: .references) else {
            throw Failure(stage: "Compose service did not report its direct dependents")
        }
        try need(references.map(\.offset) == [flow, sequence, mapping], "compose-dependents-exclude-nested-and-scalar-text")
        for location in [nested, blockText, scalar] {
            guard case .unavailable = find(draft, at: location, toward: .target) else {
                throw Failure(stage: "Compose followed a non-dependency")
            }
        }
        let ambiguous = "services:\n  db: {}\n  'db': {}\n  app:\n    depends_on: [db]\n"
        let mixed = "services:\n  db: {}\n  app:\n    depends_on: [db, ${OTHER}]\n"
        let repeated = "services:\n  db: {}\n  app:\n    depends_on:\n      db:\n        condition: service_started\n      'db':\n        condition: service_healthy\n"
        guard case .unavailable = find(ambiguous, at: (ambiguous as NSString).range(of: "[db]").location + 1, toward: .target),
              case .unavailable = find(mixed, at: (mixed as NSString).range(of: "[db,").location + 1, toward: .target),
              case .unavailable = find(repeated, at: (repeated as NSString).range(of: "'db':").location + 1, toward: .target),
              case .unavailable = find(draft + "\r\n---\r\nservices:\r\n  newer: {}", at: flow, toward: .target),
              case .unavailable = EditorYAMLDependencyNavigation.compose.find(in: draft, at: flow, toward: .target, cancelled: { true })
        else { throw Failure(stage: "Compose dependency navigation accepted an ambiguous, nonliteral or retired draft") }
        try need(["compose.yaml", "docker-compose.yml", "compose.override.yaml"].allSatisfy {
            EditorYAMLDependencyNavigation.supportsCompose(filename: $0)
        } && !EditorYAMLDependencyNavigation.supportsCompose(filename: "tasks.yaml")
            && !EditorYAMLDependencyNavigation.supportsCompose(filename: "compose.yaml.txt"),
            "compose-dependency-filename-boundary")
    }

    private static func verifyPklSyntaxModel() throws {
        let draft = ###"""
            module examples.Build
            import "https://example.invalid/example.pkl" as remote
            /* outer /* class Hidden */ function HiddenToo */
            open class Config {
              label = #"escaped \#("class Ghost)" /* ) */) "#
              generated = ##"""
                class Phantom
                function NonExecutable
              """##
              function `present λ`(value: Int): Int = value
            }
            typealias Names = List<String>
            local function $resolve(): Boolean = true
            bits = 0o17
            """###
        let (syntax, outline) = EditorPklSyntax.prepare(draft, lines: .init(draft), cancelled: { false })
        guard case .tokens(let tokens) = syntax,
              case .tokens(let context) = TextSyntax.contextTokens(draft, language: .pkl) else {
            throw Failure(stage: "Pkl lexical model")
        }
        let source = draft as NSString
        func styled(_ spelling: String, _ kind: TextSyntaxToken.Kind) -> Bool {
            tokens.contains { $0.kind == kind && source.substring(with: $0.range) == spelling }
        }
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "Settings.PKL") == .pkl
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "PklProject") == .pkl
            && TextSyntaxLanguage.pkl.lineCommentStyle == .slash, "Pkl filename and comment admission")
        try need(outline.availability == .ready && outline.entries.map(\.title) == ["examples.Build", "Config", "present λ", "Names", "$resolve"]
            && outline.entries.map(\.depth) == [0, 0, 1, 0, 0]
            && outline.entries[2].offset == source.range(of: "`present λ`").location, "Pkl declaration order and UTF-16 anchors")
        try need(styled("Config", .type) && styled("$resolve", .function) && styled("true", .literal)
            && styled("0o17", .number) && styled("/* outer /* class Hidden */ function HiddenToo */", .comment)
            && tokens.contains { $0.kind == .string && source.substring(with: $0.range).contains("class Ghost)") }
            && tokens.contains { $0.kind == .string && source.substring(with: $0.range).contains("class Phantom") },
            "Pkl keywords, nested comments and delimited strings")
        try need(context.contains { $0.kind == .string && source.substring(with: $0.range) == "`present λ`" }
            && !context.contains { $0.kind == .keyword || $0.kind == .function },
            "Pkl context keeps quoted identifiers opaque")
        let partial = "setting = #\"unterminated\r\nclass Later {}"
        let partialOutline = EditorPklSyntax.prepare(partial, lines: .init(partial), cancelled: { false }).1
        let nested = String(repeating: "/*", count: TextSyntax.maximumCommentNesting + 1)
        try need(partialOutline.availability == .limited && partialOutline.entries.map(\.title) == ["Later"]
            && TextSyntax.color(nested, language: .pkl) == .plain(.commentNesting)
            && TextSyntax.color(draft, language: .pkl) == syntax
            && TextSyntax.color(draft, language: .pkl, cancelled: { true }) == .plain(.cancelled),
            "Pkl partial draft, lexical bounds and cancellation")
    }

    private static func verifyFortranSyntaxModel() throws {
        let draft = """
            MODULE Meteor
              TYPE, PUBLIC :: Sensor
                integer :: index
              END TYPE sensor
              INTERFACE
                module subroutine Sample(value)
                  integer :: value
                end subroutine Sample
              END INTERFACE
            CONTAINS
              PURE REAL(kind=8) FUNCTION Reading(& ! next line
                ! This is still one declaration.
                & value) RESULT(r)
                type(Sensor) :: sensor
                character(*), parameter :: label = 'it''s ! &
                  &FUNCTION Ghost()'
                r = 1.5d-2 + .25_real64
                if (.TRUE.) r = r + 2.E+0
              endfunction READING
            END MODULE meteor

            SUBMODULE (Meteor) Impl
            CONTAINS
              MODULE PROCEDURE Sample
                value = 1
              END PROCEDURE Sample
            END SUBMODULE Impl
            PROGRAM Weather
              call Sample(4)
            100 END PROGRAM Weather
            """.replacingOccurrences(of: "\n", with: "\r\n")
        let lines = EditorLineIndex(draft), text = draft as NSString
        let (syntax, outline) = EditorFortranSyntax.prepare(draft, lines: lines, cancelled: { false })
        guard case .tokens(let tokens) = syntax, case .tokens(let context) = TextSyntax.contextTokens(draft, language: .fortran)
        else { throw Failure(stage: "Fortran lexical model") }
        func styled(_ spelling: String, _ kind: TextSyntaxToken.Kind) -> Bool {
            tokens.contains { $0.kind == kind && text.substring(with: $0.range) == spelling }
        }
        try need(["sample.F90", "sample.f95", "sample.f03", "sample.F08"].allSatisfy {
            EditorOpeningSupport.inlineSourceLanguage(forFilename: $0) == .fortran
        } && EditorOpeningSupport.inlineSourceLanguage(forFilename: "sample.f") != .fortran
            && TextSyntaxLanguage.fortran.lineCommentStyle == .bang, "Free-form filename and comment admission")
        try need(outline.availability == .ready
            && outline.entries.map(\.title) == ["Meteor", "Sensor", "Interface", "Sample", "Reading", "Impl", "Sample", "Weather"]
            && outline.entries.map(\.depth) == [0, 1, 1, 2, 1, 0, 1, 0]
            && outline.entries[4].offset == text.range(of: "Reading").location,
            "Case-insensitive declarations with preserved names and exact UTF-16 ranges")
        let folds = EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: draft)
        guard let procedure = outline.scopes.first(where: { $0.entry.title == "Reading" }),
              let fold = folds.block(for: procedure, lines: lines) else { throw Failure(stage: "Fortran folded declaration") }
        let hidden = text.substring(with: fold.hidden)
        try need(hidden.contains("type(Sensor)") && !hidden.contains("& value) RESULT(r)") && !hidden.contains("endfunction")
            && folds.topLevel.count == 3, "Fold a checked body while retaining the full continued header and named closing line")
        try need(styled("MODULE", .keyword) && styled("REAL", .type) && styled("1.5d-2", .number)
            && styled(".25_real64", .number) && styled("2.E+0", .number) && styled(".TRUE.", .literal)
            && styled("! next line", .comment) && TextSyntax.color(draft, language: .fortran) == syntax,
            "Fortran type, statement, real and dotted literal highlighting")
        try need(context.contains { $0.kind == .string && text.substring(with: $0.range).contains("FUNCTION Ghost()") }
            && !context.contains { $0.kind == .keyword || $0.kind == .type }, "Continued strings shield fake declarations")
        let draftChanges = "function Part()\n  r = 1\nend function Other\nprogram &\n"
        let partial = EditorFortranSyntax.prepare(draftChanges, lines: .init(draftChanges), cancelled: { false }).1
        try need(partial.availability == .limited && partial.entries.map(\.title) == ["Part"] && partial.scopes.isEmpty
            && TextSyntax.color(draft, language: .fortran, cancelled: { true }) == .plain(.cancelled), "Partial and cancelled drafts provide no unverified fold")
        try verifyFortranCallParameters()
    }

    private static func verifyFortranCallParameters() throws {
        let draft = """
        program Weather
          ! 🧭 sample from this draft
        15 CALL blend([11, 12], &
          ! held continuation
          & 2.5)
          call Blend(Scale=3.5, Reading=sample(6, 7))
          call Blend(Reading=4.5, READing=2.0)
          call Blend(   )
          call probe%Blend(51, 52)
          ! call Blend(61, 62)
        contains
          pure subroutine Blend(Reading, &
            & Scale)
          end subroutine blend
          subroutine Report()
            call BLEND([13, 14], 7.5)
          end subroutine report
          subroutine Shadow(Blend)
            call BLEND(81, 82)
          end subroutine shadow
        end program weather
        program Unrelated
          call blend(91, 92)
        end program unrelated
        """.replacingOccurrences(of: "\n", with: "\r\n")
        func query(_ needle: String, in source: String = draft, templates: Bool = false, cancelled: Bool = false)
            -> EditorCallParameterQuery.Result? {
            let (syntax, outline) = EditorFortranSyntax.prepare(source, lines: .init(source), cancelled: { false })
            let caret = (source as NSString).range(of: needle).location
            guard case .tokens(let tokens) = syntax, caret != NSNotFound else { return nil }
            return EditorCallParameterQuery(text: source, tokens: tokens, outline: outline, language: .fortran, caret: caret)
                .matches(includeArgumentTemplates: templates, cancelled: { cancelled })
        }
        let continued = query("2.5")
        try need(EditorCallParameterQuery.supports(.fortran) && EditorCallParameterQuery.supportsArgumentTemplates(.fortran)
            && continued?.name == "blend" && continued?.argument == 2
            && continued?.candidates.first?.signature == "Blend(Reading, Scale)"
            && continued?.candidates.first?.parameter == "Scale" && query("7.5")?.candidates.first?.parameter == "Scale",
            "Fortran call parameters follow a continued statement and keep the spelling from its local declaration")
        try need(query("3.5")?.argument == 1 && query("3.5")?.candidates.first?.parameter == "Scale"
            && query("6, 7")?.argument == 2 && query("6, 7")?.candidates.first?.parameter == "Reading",
            "Reordered keyword arguments and nested commas bind to the declared names")
        for needle in ["4.5", "51", "61", "81", "91", "held continuation"] {
            try need(query(needle) == nil, "Refuse duplicate keyword, dynamic calls, comments, shadowing, and unrelated procedures")
        }
        let ambiguous = draft.replacingOccurrences(of: "  subroutine Report()", with: "  subroutine Blend()\r\n  end subroutine Blend\r\n  subroutine Report()")
        try need(query("2.5", in: ambiguous) == nil && query("2.5", templates: true) == nil && query("2.5", cancelled: true) == nil,
            "Ambiguous, populated and cancelled Fortran requests fail closed")
        let offset = (draft as NSString).range(of: "   )").location
        guard let proposal = query("   )", templates: true), let template = proposal.candidates.first?.argumentTemplate else {
            throw Failure(stage: "Prepare editable keyword fields from the contained Fortran declaration")
        }
        var fields = template.positions(startingAt: offset)
        var inserted = draft
        let interior = NSRange(location: offset, length: 3)
        if let range = Range(interior, in: draft) { inserted.replaceSubrange(range, with: template.text) }
        let first = (inserted as NSString).substring(with: fields.current)
        let second = (inserted as NSString).substring(with: fields.step(forward: true).selection)
        let exit = fields.step(forward: true)
        try need(proposal.emptyArguments == interior && template.language == .fortran
            && inserted.contains("call Blend(Reading=<#Reading#>, Scale=<#Scale#>)")
            && first == "<#Reading#>" && second == "<#Scale#>" && exit.finished
            && exit.selection.location == offset + template.text.utf16.count + 1,
            "Only the empty interior is replaced, and Tab moves through both fields to the closing parenthesis")
        let imported = draft.replacingOccurrences(of: "program Weather", with: "program Weather\r\n  use Other")
        let split = draft.replacingOccurrences(of: "call Blend(   )", with: "call Blend(&\r\n &   )")
        try need(query("   )", in: imported, templates: true) == nil
            && query("   )", in: split, templates: true) == nil && query("   )", in: ambiguous, templates: true) == nil,
            "Insertion requires one unambiguous contained declaration and an empty single-line argument list")
    }

    private static func verifyFortranProjectDeclarations(in evidenceRoot: URL) async throws {
        let root = evidenceRoot.appendingPathComponent("Fortran Project", isDirectory: true)
        let programURL = root.appendingPathComponent("Meteor.F90")
        let partialURL = root.appendingPathComponent("Partial.f08")
        let fixedURL = root.appendingPathComponent("Legacy.f")
        let program = """
            MODULE Weather
            TYPE :: WeatherSensor
              INTEGER :: value
            END TYPE WeatherSensor
            CONTAINS
            ! SUBROUTINE WeatherFake()
            REAL FUNCTION WeatherReading()
              WeatherReading = 42
            END FUNCTION WeatherReading
            END MODULE Weather
            """
        try await Task.detached {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            try Data(program.utf8).write(to: programURL, options: .withoutOverwriting)
            try Data("MODULE WeatherPartial\n".utf8).write(to: partialURL, options: .withoutOverwriting)
            try Data(program.utf8).write(to: fixedURL, options: .withoutOverwriting)
        }.value
        let service = LocalFileSystem()
        let scope = try await service.prepareProjectText(in: root)
        let query = EditorProjectTextSearch.Query.declarations(.init("wEaThEr"))
        let request = try EditorProjectTextSearch.metadataRequest(for: query, language: .fortran)
        let listing = try await service.boundedEntries(in: root, within: root)
        try need(EditorProjectTextSearch.languages(declarationsOnly: true).contains(.fortran), "Fortran appears in the project language filter")
        let candidates = listing.entries.filter(request.matches)
        try need(Set(candidates.map(\.url)) == [programURL, partialURL], "Fortran project search admits free-form source only")
        let batch = try await service.readProjectText(candidates[...], within: scope)
        let report = try EditorProjectTextSearch.find(batch, query: query, remainingMatches: 20)
        try need(report.searched == 1 && report.skipped == 1 && !report.matchesLimited
            && report.matches.map(\.preview) == ["Weather", "WeatherSensor", "WeatherReading"]
            && report.matches.allSatisfy { $0.entry.url == programURL }, "Fortran project search finds checked declarations only")
        guard case .declaration(let function, .fortran) = report.matches.last?.destination else {
            throw Failure(stage: "Project result retains the Fortran declaration")
        }
        try need(function.offset == (program as NSString).range(of: "WeatherReading").location, "Project result carries the same exact caret")
    }

    private static func verifyGoBuildConstraintModel() throws {
        func outline(_ source: String) -> EditorDocumentOutline {
            EditorDocumentOutline.prepare(text: source, syntax: TextSyntax.color(source, language: .go),
                language: .go, lines: EditorLineIndex(source), cancelled: { false })
        }
        let modern = """
        /* Generated 🧭
        //go:build hidden
        */
        //go:build (darwin || linux) && !cgo
        // +build darwin linux

        package generated
        //go:build too_late
        func Count() int { return 3 }
        """
        let current = outline(modern)
        let expected = "//go:build (darwin || linux) && !cgo"
        try need(current.entries.map(\.title) == [expected, "Count"] && current.entries.map(\.line) == [4, 9],
                 "go-build-constraint-header-and-declarations")
        try need(current.entries.first?.offset == (modern as NSString).range(of: expected).location
            && current.entries.first?.kind == .property, "go-build-constraint-caret-offset")
        let legacy = "// +build darwin linux\r\n// +build !cgo\r\n\r\npackage generated\r\n"
        try need(outline(legacy).entries.map(\.title) == ["// +build darwin linux", "// +build !cgo"],
                 "go-build-constraint-legacy-lines")
        let other = "//go:builder helper\n//go:build   \npackage generated\nvar value = \"//go:build data\"\n"
        try need(outline(other).entries.isEmpty, "go-build-constraint-distinguishes-ordinary-comments-and-strings")
    }

    private static func verifyGoEmbedModel() throws {
        let source = """
        //go:build darwin

        package generated
        import "embed"
        const quoted = "//go:embed hidden"
        var raw = `
        //go:embed raw
        `
        /*
        //go:embed block
        */
        //go:embed license.txt
        // A comment above the declaration.
        var license   string

        //go:embed assets/*
        //go:embed "file name.htm"
        var assets embed.FS

        //go:embedding unrelated
        var embedded []byte
        //go:embed blank
        var first, second string
        //go:embed assigned
        var value = ""
        //go:embed interrupted
        /* a block comment */
        var notEmbedded string
        func Count() int {
            //go:embed local
            var local []byte
            return len(local)
        }
        """
        let windows = source.replacingOccurrences(of: "\n", with: "\r\n")
        let outline = EditorDocumentOutline.prepare(text: windows, syntax: TextSyntax.color(windows, language: .go),
            language: .go, lines: EditorLineIndex(windows), cancelled: { false })
        let expected = ["//go:build darwin", "//go:embed license.txt", "//go:embed assets/*",
            "//go:embed \"file name.htm\"", "Count"]
        try need(outline.entries.map(\.title) == expected && outline.scopes.map(\.entry.title) == ["Count"],
            "go-embed-shows-top-level-line-directives-with-a-single-variable")
        try need(outline.entries.dropLast().allSatisfy {
            $0.kind == .property && $0.offset == (windows as NSString).range(of: $0.title).location
        }, "go-embed-preserves-raw-pattern-spelling-and-caret")
    }

    private static func verifyGoManifestModel() throws {
        let module = """
        module example.test/generated
        go 1.24
        require ( // dependencies
            example.test/a v1.2.3 // indirect
            example.test/b v2.1.0
        )
        replace example.test/a => "./Library // Generated"
        """.replacingOccurrences(of: "\n", with: "\r\n")
        let lines = EditorLineIndex(module)
        let (syntax, report) = EditorGoManifestSyntax.prepare(module, format: .module, lines: lines, cancelled: { false })
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "go.mod") == .goModule
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "go.work") == .goWorkspace
            && EditorOpeningSupport.key(forFilename: "go.work.sum") == "gosums"
            && EditorOpeningSupport.recommendedTarget(for: "mod") == .systemDefault
            && TextSyntaxLanguage.goModule.lineCommentStyle == .slash,
            "Only recognized Go manifest and checksum families should use the Go editor route")
        try need(report.availability == .ready && report.entries.map(\.line) == [1, 2, 3, 4, 5, 7]
            && report.entries.map(\.depth) == [0, 0, 0, 1, 1, 0] && report.scopes.count == 1,
            "Go directives or grouped dependencies did not retain their source lines")
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "Go manifest tokens were unavailable") }
        let source = module as NSString
        let comments = tokens.filter { $0.kind == .comment }.map { source.substring(with: $0.range) }
        let keywords = tokens.filter { $0.kind == .keyword }.map { source.substring(with: $0.range) }
        try need(comments == ["// dependencies", "// indirect"] && keywords == ["module", "go", "require", "replace"]
            && tokens.contains { $0.kind == .string && source.substring(with: $0.range) == "\"./Library // Generated\"" }
            && TextSyntax.color(module, language: .goModule) == syntax,
            "The Go manifest mistook a quoted path for a comment or misclassified a version block")
        let folds = EditorFoldIndex([], scopes: report.scopes, lines: lines, text: module)
        try need(folds.byLine[3].map { NSMaxRange($0.hidden) == lines.start(ofLine: 6) } == true,
            "The Go dependency fold hid the closing parenthesis")

        let workspace = "go 1.24\nuse (\n  \"./Support 💾\"\n)\nreplace example.test/a => ./lib"
        let (_, work) = EditorGoManifestSyntax.prepare(workspace, format: .workspace, lines: .init(workspace), cancelled: { false })
        try need(work.entries.map(\.title) == ["go 1.24", "use", "\"./Support 💾\"", "replace example.test/a => ./lib"]
            && work.scopes.count == 1,
            "The Go workspace lost an exact quoted Unicode folder or replacement")
        let unfinished = "use (\n  ./One"
        let (_, partial) = EditorGoManifestSyntax.prepare(unfinished, format: .workspace, lines: .init(unfinished), cancelled: { false })
        let foreign = "future (\n  go 9.0\n)\ngo 1.24"
        let (_, unknown) = EditorGoManifestSyntax.prepare(foreign, format: .module, lines: .init(foreign), cancelled: { false })
        try need(partial.availability == .limited && partial.scopes.isEmpty && unknown.entries.map(\.title) == ["go 1.24"]
            && TextSyntax.color(workspace, language: .goWorkspace, cancelled: { true }) == .plain(.cancelled),
            "Go manifest structure advertised a speculative fold, unsupported setting or cancelled result")
    }

    private static func verifyPrismaSyntaxModel() throws {
        let draft = #"""
        // 🧭 model Commented {}
        datasource db {
          provider = "postgresql"
          url = env("GENERATED_DATABASE_URL")
        }
        generator client {
          provider = "prisma-client"
        }
        /* model Hidden { } */
        model User {
          id Int @id @default(autoincrement())
          active Boolean @default(true)
          handle String? @db.VarChar(255)
          posts Post[] @relation(
            fields: [id],
            references: [id]
          )
          notes String @default("literal \" } model Fake {")
          @@index([handle])
        }
        enum Role {
          OWNER @map("owner")
          EDITOR
        }
        type Address {
          city String
        }
        view UserMetrics {
          total Int
        }
        model mixin Audit {
          createdAt DateTime @default(now())
        }
        """#.replacingOccurrences(of: "\n", with: "\r\n")
        let lines = EditorLineIndex(draft), source = draft as NSString
        let (syntax, outline) = EditorPrismaSyntax.prepare(draft, lines: lines, cancelled: { false })
        guard case .tokens(let tokens) = syntax, case .tokens(let structure) = TextSyntax.contextTokens(draft, language: .prisma)
        else { throw Failure(stage: "Prisma lexical model") }
        func styled(_ spelling: String, _ kind: TextSyntaxToken.Kind) -> Bool {
            tokens.contains { $0.kind == kind && source.substring(with: $0.range) == spelling }
        }
        try need(EditorOpeningSupport.inlineSourceLanguage(forFilename: "contract.PRISMA") == .prisma
            && TextSyntaxLanguage.prisma.lineCommentStyle == .slash && TextSyntax.color(draft, language: .prisma) == syntax,
            "Prisma filename, inline color and comment support")
        try need(outline.availability == .ready
            && outline.entries.filter { $0.depth == 0 }.map(\.title) == ["db", "client", "User", "Role", "Address", "UserMetrics", "Audit"]
            && outline.entries.filter { $0.depth == 1 }.map(\.title)
                == ["provider", "url", "provider", "id", "active", "handle", "posts", "notes", "OWNER", "EDITOR", "city", "total", "createdAt"],
            "Prisma model and contract sections ignore continued attributes, comments and quoted definitions")
        let folds = EditorFoldIndex([], scopes: outline.scopes, lines: lines, text: draft)
        guard let user = outline.scopes.first(where: { $0.entry.title == "User" }), let fold = folds.block(for: user, lines: lines)
        else { throw Failure(stage: "Prisma model scope and fold") }
        try need(user.entry.offset == source.range(of: "User {").location
            && source.substring(with: fold.hidden).contains("@@index([handle])")
            && outline.scope(containing: source.range(of: "handle String?"))?.entry == user.entry,
            "Exact UTF-16 outline and model folding")
        try need(styled("@db.VarChar", .keyword) && styled("@@index", .keyword) && styled("255", .number)
            && styled("env", .function) && styled("DateTime", .type) && styled("handle", .property) && styled("true", .literal),
            "Prisma attributes, fields, scalar types and functions")
        try need(structure.contains { $0.kind == .string && source.substring(with: $0.range).contains("model Fake") }
            && !structure.contains { $0.kind == .property || $0.kind == .keyword }, "Prisma structural tokens keep quoted source opaque")
        let partial = "model Broken {\n  one String @map(]\n}\nmodel Good {\n  two Int\n}"
        let partialOutline = EditorPrismaSyntax.prepare(partial, lines: .init(partial), cancelled: { false }).1
        try need(partialOutline.availability == .limited && partialOutline.scopes.map(\.entry.title) == ["Good"]
            && TextSyntax.color(draft, language: .prisma, cancelled: { true }) == .plain(.cancelled),
            "Prisma malformed blocks offer no fold and cancellation yields no stale result")
    }

    private static func verifyPrismaTypeNavigationModel() throws {
        let draft = #"""
        // 🧭 model User { }
        datasource settings {
          opening = "User"
        }
        model User {
          manager User?
          role Access
        }
        model Task {
          owner User
          watchers User[] @relation(
            references: [User]
          )
          note String @default("User")
          // teammate User
        }
        enum Access {
          User
        }
        """#.replacingOccurrences(of: "\n", with: "\r\n")
        let source = draft as NSString
        let declaration = source.range(of: "model User {", options: .backwards).location + "model ".utf16.count
        let fields = [("manager User?", "manager "), ("owner User", "owner "), ("watchers User[]", "watchers ")].map {
            source.range(of: $0.0).location + $0.1.utf16.count
        }
        func query(_ offset: Int, _ direction: EditorDraftReferenceDirection, text: String = draft) -> EditorDraftReferenceResult {
            EditorPrismaSyntax.findType(in: text, at: offset, toward: direction, cancelled: { false })
        }
        guard case .matches("User", let destination, false) = query(fields[0], .target),
              case .matches("User", let uses, false) = query(declaration, .references),
              case .matches("Access", let enumTarget, false) = query(source.range(of: "Access").location, .target) else {
            throw Failure(stage: "Missing local Prisma type or field reference")
        }
        try need(destination.map(\.offset) == [declaration] && uses.map(\.offset) == fields
            && enumTarget.map(\.offset) == [source.range(of: "enum Access").location + "enum ".utf16.count],
            "Prisma type references follow only direct typed fields, with exact CRLF offsets")
        for point in [source.range(of: "references: [User]").location + "references: [".utf16.count,
                      source.range(of: "teammate User").location + "teammate ".utf16.count,
                      source.range(of: "note String").location + "note ".utf16.count] {
            guard case .unavailable = query(point, .target) else { throw Failure(stage: "Prisma non-type offered navigation") }
        }
        guard case .unavailable = query(fields[0], .target, text: draft + "\nmodel User {}"),
              case .unavailable = query(fields[0], .target, text: draft + "\nmodel Truncated {"),
              case .unavailable = EditorPrismaSyntax.findType(in: draft, at: fields[0], toward: .target, cancelled: { true }) else {
            throw Failure(stage: "Prisma ambiguous, incomplete or cancelled draft yielded a target")
        }
        for (language, header) in [(TextSyntaxLanguage.prisma, "model User "), (.wgsl, "fn main() ")] {
            try need(EditorBracketPairing.plan("{", prefix: header, next: nil, ownsNextClose: false,
                language: language, enabled: true) == .insert("{}", 125)
                && EditorBracketPairing.plan("{", prefix: "// generated comment ", next: nil, ownsNextClose: false,
                    language: language, enabled: true) == .native, "Prisma and WGSL pair brackets only in code")
            let draft = header + "{}"
            let caret = r(header.utf16.count + 1)
            guard case .replace(let change) = EditorIndentation.plan(.newline, text: draft, selection: caret,
                preferences: .fresh, maximumBytes: 4_096, language: language), change.text == "\n    \n" else {
                throw Failure(stage: "Structural indentation did not place the caret inside the braces")
            }
        }
    }

    private static func verifyCUESyntaxModel() throws {
        let template = ####"""
        package fixture
        import "strings"
        // #HiddenInComment: {}
        #Server: {
            port?: int & >=1
            "label-key"!: string
            message: #"plain " quote \#(strings.ToUpper("fake: {})"))"#
            endpoints: [
                { url: "https://example.invalid" },
            ]
            rawBytes: '''
                hidden: {fake: true}
                '''
        }
        住址: #Server
        _#Hidden: { 𐐀name: bool }
        let defaults = {
            fallback: _|_
        }
        """####
        for newlines in ["\n", "\r\n"] {
            let source = template.replacingOccurrences(of: "\n", with: newlines)
            let native = source as NSString
            let syntax = TextSyntax.color(source, language: .cue)
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "CUE lexical model") }
            let outline = EditorDocumentOutline.prepare(text: source, syntax: syntax,
                language: .cue, lines: .init(source), cancelled: { false })
            try need(outline.availability == .ready
                && outline.entries.map(\.title) == ["#Server", "port", "label-key", "message", "endpoints", "url", "rawBytes",
                    "住址", "_#Hidden", "𐐀name", "defaults", "fallback"], "cue-direct-fields-and-definitions")
            try need(outline.entries.first?.kind == .type
                && outline.entries.first(where: { $0.title == "𐐀name" })?.offset == native.range(of: "𐐀name").location
                && outline.entries.first(where: { $0.title == "url" })?.depth == 3, "cue-utf16-navigation")
            try need(outline.scopes.map(\.entry.title) == ["#Server", "endpoints", "defaults"]
                && outline.scopes.last?.end == native.length, "cue-struct-and-list-folds-only-when-closed")
            func has(_ spelling: String, kind: TextSyntaxToken.Kind) -> Bool {
                tokens.contains { $0.kind == kind && native.substring(with: $0.range).contains(spelling) }
            }
            try need(has("import", kind: .keyword) && has("label-key", kind: .property) && has("hidden:", kind: .string)
                && has("fake: {}", kind: .string) && has("#HiddenInComment", kind: .comment) && has("_|_", kind: .literal),
                "cue-raw-interpolation-comments-and-literals")
        }
        let partial = "#Draft: {\n safe?: string\n wording: \"\"\"\n hidden: 4\n"
        let outline = EditorCUESyntax.prepare(partial, lines: .init(partial), cancelled: { false }).1
        try need(outline.availability == .limited && outline.entries.map(\.title) == ["#Draft", "safe", "wording"] && outline.scopes.isEmpty,
            "cue-incomplete-draft-keeps-only-checked-entries")
        try need(TextSyntax.color(String(repeating: "#", count: 50), language: .cue) == .plain(.stringNesting)
            && TextSyntax.color(template, language: .cue, cancelled: { true }) == .plain(.cancelled),
            "cue-cancellation-and-raw-delimiter-bound")
        try need(EditorOpeningSupport.syntax(forFilename: "Generated.CUE") == .cue
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Generated.cue") == .cue
            && TextSyntaxLanguage.cue.lineCommentStyle == .slash, "cue-supported-editor-and-inline-document")
    }

    private static func verifyFishSyntaxModel() throws {
        let template = #"""
        #!/usr/bin/env fish
        function paint-row --description 'not; end'
            if test -n "$argv[1]"
                echo word#literal
                echo "$(echo "a; end"; echo done)" (echo '; end')
            else if test -n "$colour"
                echo $colour # end
            else
                true; and begin
                    for value in red blue
                        echo $value
                    end
                end
            end
        end
        function final; echo ok; end
        """#
        for lineBreak in ["\n", "\r\n"] {
            let source = template.replacingOccurrences(of: "\n", with: lineBreak)
            let native = source as NSString
            let syntax = TextSyntax.color(source, language: .fish)
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "fish lexical model") }
            let outline = EditorDocumentOutline.prepare(text: source, syntax: syntax,
                language: .fish, lines: .init(source), cancelled: { false })
            try need(outline.availability == .ready && outline.entries.map(\.title) == ["paint-row", "final"]
                && outline.entries.allSatisfy { $0.kind == .function && $0.depth == 0 }, "fish-outline-and-block-pairing")
            let functionEnd = native.range(of: "end\(lineBreak)function final").location + 3
            try need(outline.scopes.map(\.entry.title) == ["paint-row"] && outline.scopes.first?.end == functionEnd,
                "fish-completed-function-fold")
            func has(_ spelling: String, kind: TextSyntaxToken.Kind) -> Bool {
                tokens.contains { $0.kind == kind && native.substring(with: $0.range) == spelling }
            }
            try need(has("# end", kind: .comment) && !has("#literal", kind: .comment)
                && has(#""$(echo "a; end"; echo done)""#, kind: .string) && has("(echo '; end')", kind: .string)
                && has("$value", kind: .property), "fish-quoted-substitutions-and-comments")
            try need(TextSyntaxLanguage.detected(in: source) == .fish, "fish-shebang-detection")
        }
        let partial = "function unfinished\n echo \"end"
        let outline = EditorFishSyntax.prepare(partial, lines: .init(partial), cancelled: { false }).1
        try need(outline.availability == .limited && outline.entries.map(\.title) == ["unfinished"] && outline.scopes.isEmpty,
            "fish-incomplete-draft-without-false-fold")
        let deep = "echo " + String(repeating: "(", count: 130)
        try need(TextSyntax.color(deep, language: .fish) == .plain(.stringNesting)
            && TextSyntax.color(template, language: .fish, cancelled: { true }) == .plain(.cancelled),
            "fish-cancellation-and-nesting-bound")
        try need(EditorOpeningSupport.syntax(forFilename: "Generated.FISH") == .fish
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Generated.fish") == .fish
            && TextSyntaxLanguage.fish.lineCommentStyle == .hash, "fish-extension-shebang-and-comment-command")
    }

    private static func verifyTypstSyntaxModel() throws {
        let template = ##"""
        = Planning
        #let badge(label, accent: blue) = [#label]
        #let tolerance = 20
        #let palette = (
            notice: "/* qualified */ and \"literal\"",
            flags: true,
        )
        See <notes> and @notes. A link https://example.invalid/path and more.
        /* Outside /* nested */
        = Hidden in comment
        */
        ```typ
        = Hidden in raw text
        #let hidden(x) = x
        ```
        $
        = Hidden in math
        $
        == Evidence
        #badge("Generated")
        = Findings
        Final line.
        """##
        for lineBreak in ["\n", "\r\n"] {
            let source = template.replacingOccurrences(of: "\n", with: lineBreak)
            let lines = EditorLineIndex(source)
            let syntax = TextSyntax.color(source, language: .typst)
            guard case .tokens(let tokens) = syntax else { throw Failure(stage: "Typst lexical model") }
            let outline = EditorDocumentOutline.prepare(text: source, syntax: syntax, language: .typst, lines: lines, cancelled: { false })
            try need(outline.availability == .ready && outline.entries.map(\.title) == ["Planning", "badge", "tolerance", "palette", "Evidence", "Findings"]
                && outline.entries.map(\.kind) == [.heading, .function, .property, .property, .heading, .heading],
                "typst-source-heading-and-binding-limits")
            try need(outline.scopes.map(\.entry.title) == ["Planning", "Evidence", "Findings"]
                && outline.scopes.first?.end == (source as NSString).range(of: "= Findings").location,
                "typst-folds-sections-through-next-heading")
            let nativeSource = source as NSString
            func contains(_ kind: TextSyntaxToken.Kind, _ needle: String) -> Bool {
                tokens.contains { $0.kind == kind && nativeSource.substring(with: $0.range).contains(needle) }
            }
            try need(contains(.comment, "Hidden in comment") && contains(.string, "Hidden in raw text")
                && contains(.string, "qualified") && contains(.type, "<notes>") && contains(.type, "@notes")
                && contains(.type, "https://example.invalid/path") && contains(.literal, "true"),
                "typst-opaque-code-strings-and-inert-markup")
        }
        let partial = "= Current\n```typ\n= Hidden\n"
        let unfinished = EditorTypstSyntax.prepare(partial, lines: .init(partial), cancelled: { false }).1
        try need(unfinished.availability == .limited && unfinished.entries.map(\.title) == ["Current"] && unfinished.scopes.isEmpty,
            "typst-dangling-fence-keeps-headings-without-a-false-fold")
        let deep = String(repeating: "/* ", count: 40)
        try need(TextSyntax.color(deep, language: .typst) == .plain(.commentNesting)
            && TextSyntax.color(template, language: .typst, cancelled: { true }) == .plain(.cancelled), "typst-cancel-and-depth-limits")
        try need(EditorOpeningSupport.syntax(forFilename: "Generated.TYP") == .typst
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Generated.typ") == .typst
            && TextSyntaxLanguage.typst.lineCommentStyle == .slash, "typst-editor-and-inline-routing")
    }

    private static func verifyNotebookSourceModel() throws {
        let draft = #"""
        {
          "nbformat": 4, "nbformat_minor": 5,
          "metadata": { "language_info": { "name": "python" } },
          "cells": [
            { "cell_type": "markdown", "source": ["## Model\n", "A [link](https://example.invalid) and ![diagram](attachment:figure)."],
              "attachments": {"figure": {"image/png": "UNREAD_ATTACHMENT"}} },
            { "cell_type": "code", "source": ["def fit():\n", "    return 3\n"],
              "outputs": [{"data": {"text/html": "<script>UNREAD_SAVED_OUTPUT</script>"}}] },
            { "cell_type": "raw", "source": "<div>Literal notebook source</div>" }
          ]
        }
        """#
        guard let value = EditorDocumentPreview.prepare(draft, format: .notebook, cancelled: { false }),
              case .document(let blocks) = value else { throw Failure(stage: "notebook-preparation") }
        let sourceHeaders = blocks.filter { $0.sourceOffset != nil }
        try need(sourceHeaders.count == 3 && sourceHeaders[1].spans.first?.text == "Cell 2 · Python"
            && blocks.contains { $0.kind == .code && $0.codeTokens.contains { $0.kind == .keyword } },
            "notebook-cells-and-python-color")
        let pane = EditorDocumentPreviewPane(format: .notebook, palette: .adaptive)
        let generation = UUID()
        pane.present(value, for: generation)
        let rendered = pane.reading.textView
        try need(!rendered.isEditable && !rendered.importsGraphics && pane.canNavigate && rendered.string.contains("Literal notebook source")
            && rendered.string.contains("diagram") && !rendered.string.contains("UNREAD_"), "notebook-renders-inert-source-only")
        var linked = false
        if let storage = rendered.textStorage {
            storage.enumerateAttribute(.link, in: .init(location: 0, length: storage.length)) { value, _, _ in
                linked = linked || value != nil
            }
        }
        try need(!linked, "notebook-markdown-links-remain-inert")
        let returnLine = (rendered.string as NSString).range(of: "return 3")
        let expected = (draft as NSString).range(of: #"{ "cell_type": "code""#).location
        let format = TextDocumentFormat(bom: false, lineEnding: .lf)
        let outlineRequest = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: UUID(),
            text: draft, format: format, language: .json, options: .init(usesNotebookOutline: true))
        let previewRequest = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: UUID(),
            text: draft, format: format, language: .json, options: .init(documentPreview: .notebook, usesNotebookOutline: true))
        guard case .presentation(let outlineOnly) = EditorPreparationOwner.prepare(outlineRequest, .init()),
              case .presentation(let outlinedPreview) = EditorPreparationOwner.prepare(previewRequest, .init())
        else { throw Failure(stage: "notebook-outline-preparation") }
        try need(outlineOnly.documentPreview == nil && outlineOnly.outline == outlinedPreview.outline
            && outlinedPreview.documentPreview?.format == .notebook
            && outlineOnly.outline.entries.map(\.title) == ["Cell 1 · Markdown", "Cell 2 · Python", "Cell 3 · Raw text"]
            && outlineOnly.outline.entries.map(\.offset) == sourceHeaders.compactMap(\.sourceOffset)
            && outlineOnly.outline.entries[1].displayTitle == "Cell 2 · Python · def fit():"
            && outlineOnly.outline.entries.allSatisfy { !$0.displayTitle.contains("UNREAD_") },
            "notebook-outline-navigates-buffer-without-rendering-or-exposing-saved-output")
        var jumped: Int?
        pane.onSource = { source, inspected in if inspected == generation { jumped = source.offset } }
        rendered.setSelectedRange(returnLine)
        pane.sourceButton.performClick(nil)
        try need(jumped == expected, "notebook-code-jumps-to-exact-json-cell")
        let original = draft as NSString
        let source = original.range(of: "return 3").location
        let meta = original.range(of: "language_info").location
        try need(pane.reveal(sourceLine: 1, sourceOffset: source, generation: generation)
            && rendered.selectedRange().location == (rendered.string as NSString).range(of: "Cell 2 · Python").location
            && !pane.reveal(sourceLine: 1, sourceOffset: meta, generation: generation)
            && !pane.reveal(sourceLine: 1, sourceOffset: source, generation: UUID()),
            "notebook-preview-follows-only-the-exact-current-cell")
        let copied = EditorNotebookPreview.cellSource(in: draft, selection: .init(location: source, length: 0), cancelled: { false })
        guard case .found(let index, let text) = copied else { throw Failure(stage: "notebook-copy-source-lookup") }
        try need(index == 2 && text == "def fit():\n    return 3\n", "notebook-copy-includes-only-decoded-cell-source")
        let first = outlineOnly.outline.entries[0].offset
        guard case .found(let markdownIndex, let markdownSource) = EditorNotebookPreview.cellSource(in: draft,
            selection: .init(location: first, length: 0), cancelled: { false }) else { throw Failure(stage: "notebook-copy-markdown") }
        try need(markdownIndex == 1 && markdownSource.hasPrefix("## Model\n") && markdownSource.contains("attachment:figure")
            && !markdownSource.contains("UNREAD_"), "notebook-copy-keeps-unrendered-markdown")
        guard case .noSelectedCell = EditorNotebookPreview.cellSource(in: draft, selection: .init(location: meta, length: 0), cancelled: { false }),
              case .noSelectedCell = EditorNotebookPreview.cellSource(in: draft,
                selection: .init(location: first, length: source - first), cancelled: { false })
        else { throw Failure(stage: "notebook-copy-refuses-metadata-and-mixed-cell-selection") }
        let empty = #"{"nbformat":4,"nbformat_minor":0,"cells":[{"cell_type":"raw","source":""}]}"#
        guard case .emptyCell = EditorNotebookPreview.cellSource(in: empty, selection: (empty as NSString).range(of: "cell_type"),
            cancelled: { false }) else { throw Failure(stage: "notebook-copy-empty-cell") }

        let packed = #"{"nbformat":4,"nbformat_minor":0,"metadata":{"note":"Generated 🧭"},"c\u0065lls":[{"cell_type":"raw","source":"First"},{"cell_type":"code","source":"Second"}]}"#
        guard let compact = EditorDocumentPreview.prepare(packed, format: .notebook, cancelled: { false }) else {
            throw Failure(stage: "notebook-compact-preparation")
        }
        let compactGeneration = UUID()
        pane.present(compact, for: compactGeneration)
        let second = (packed as NSString).range(of: "Second").location
        try need(pane.reveal(sourceLine: 1, sourceOffset: second, generation: compactGeneration)
            && rendered.selectedRange().location == (rendered.string as NSString).range(of: "Cell 2 · Code").location,
            "notebook-single-line-escaped-key-and-utf16-position")
        try need(EditorOpeningSupport.syntax(forFilename: "Report.ipynb") == .json
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Report.ipynb") == nil
            && EditorDocumentPreview.Format.notebook.supports(.json), "notebook-editor-only-format")

        let cells = Array(repeating: #"{"cell_type":"raw","source":"text"}"#, count: 129).joined(separator: ",")
        let tooMany = "{\"nbformat\":4,\"nbformat_minor\":0,\"cells\":[" + cells + "]}"
        let duplicate = draft.replacingOccurrences(of: #""nbformat": 4"#, with: #""nbformat": 4, "nbformat": 3"#)
        for refused in [tooMany, duplicate, draft.replacingOccurrences(of: #""nbformat": 4"#, with: #""nbformat": 3"#)] {
            guard case .unavailable = EditorDocumentPreview.prepare(refused, format: .notebook, cancelled: { false })
            else { throw Failure(stage: "notebook-refuse-unsupported-format") }
            let request = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: UUID(), text: refused,
                format: format, language: .json, options: .init(usesNotebookOutline: true))
            guard case .presentation(let limited) = EditorPreparationOwner.prepare(request, .init()),
                  limited.outline.availability == .limited && limited.outline.entries.isEmpty
            else { throw Failure(stage: "notebook-refuse-stale-cell-outline") }
            guard case .unavailable = EditorNotebookPreview.cellSource(in: refused, selection: .init(location: 0, length: 0),
                cancelled: { false }) else { throw Failure(stage: "notebook-copy-refuses-invalid-document") }
        }
        try need(EditorDocumentPreview.prepare(draft, format: .notebook, cancelled: { true }) == nil, "notebook-cancel")
        try need(EditorNotebookPreview.cellSource(in: draft, selection: .init(location: source, length: 0),
            cancelled: { true }) == nil, "notebook-copy-cancel")
    }

    private static func verifyCargoFeatureReference() throws {
        let source = #"""
        [package]
        name = "example" # 🧭
        ["features"]
        default = [
            # "fake"
            "enabled\u002Dplus", "dep:serde", "serde?/derive", "δόση",
        ]
        "enabled-plus" = []
        'δόση' = []
        [dependencies]
        serde = { version = "1", features = ["enabled-plus"] }
        """#
        let text = source as NSString
        func result(_ value: String, in draft: String? = nil) -> EditorDraftReferenceResult {
            let draft = draft ?? source
            let match = (draft as NSString).range(of: value, options: .literal)
            return EditorTOMLOutline.cargoFeature(in: draft, at: match.location, cancelled: { false })
        }
        let first = text.range(of: #""enabled-plus" = []"#).location
        let second = text.range(of: "'δόση'").location
        guard case .matches("enabled-plus", let left, false) = result(#"enabled\u002Dplus"#),
              case .matches("δόση", let right, false) = result(#""δόση""#) else {
            throw Failure(stage: "Cargo literal feature references")
        }
        try need(left.map(\.offset) == [first] && right.map(\.offset) == [second],
            "Cargo resolves exact local feature keys including quoted and Unicode spellings")
        for value in ["dep:serde", "serde?/derive", "fake", #"features = ["enabled-plus"]"#] {
            guard case .unavailable = result(value) else { throw Failure(stage: "Cargo unrelated or dependency feature") }
        }
        let duplicate = source + "\n[features]\nenabled-extra = []\n"
        guard case .unavailable = result(#"enabled\u002Dplus"#, in: duplicate),
              case .unavailable = EditorTOMLOutline.cargoFeature(in: source, at: first, cancelled: { true }) else {
            throw Failure(stage: "Cargo ambiguous or cancelled reference")
        }
    }

    private static func verifyTOMLDefinitionDiagnostics() throws {
        let valid = """
        "é" = 1
        "e\u{0301}" = 2
        [outer.nested.leaf]
        count = 1
        [outer]
        nested.version = 3
        options = { a.b = 1, a.c = 2, modules = [{name = 'a'}, {name = 'b'}] }
        [[persons]]
        label = 'Alice'
        [persons.metadata]
        code = 1
        [[persons]]
        label = 'Bob'
        [persons.metadata]
        code = 2
        """
        let examples: [(draft: String, marker: String?, issue: String?)] = [
            (valid, nil, nil),
            ("[[items]]\nname = 1\n[[items]]\nname = 2\n", nil, nil),
            ("\"🧭\" = 1\r\nlabel = 1\r\n" + #""l\u0061bel" = 2"# + "\r\n", #""l\u0061bel""#, "This TOML key is already defined."),
            ("a.text = 1\n" + #"a."text" = 2"#, #""text""#, "This TOML key is already defined."),
            ("a = 1\n" + #"'a'.child = 2"#, "'a'", "This TOML value cannot also be a table."),
            ("[outer.nested]\ncount = 1\n[outer]\n" + #""nested".value = 1"#, #""nested""#,
                "A dotted key cannot redefine this declared table."),
            ("[main]\nname = 'first'\n[\"main\"]\n", #""main""#, "This TOML table is already defined or uses an existing key."),
            ("opts = { a = {b = 1}, 'a'.other = 2 }\n", "'a'", "This TOML value cannot also be a table."),
            ("opts = [{ name = 'ok' }, { name = 'one', 'name' = 'two' }]\n", "'name'", "This TOML key is already defined."),
        ]
        let editor = NativeTextEditorWindow(displayName: "Generated TOML definitions", installChrome: { _ in })
        defer { editor.finishClose() }
        editor.selectLanguage(.toml)
        guard let window = editor.window, let content = window.contentView,
              let pill = UIVerification.viewTree(from: content).first(where: { $0.accessibilityIdentifier() == "editor-issues" }) as? NSButton else {
            throw Failure(stage: "toml-definition-issue-control")
        }
        for (index, example) in examples.enumerated() {
            let document = try TextDocumentValue.original(Data(example.draft.utf8))
            editor.surface.install(document)
            let generation = editor.surface.generation
            let request = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: generation, text: document.text,
                format: document.format, language: .toml)
            guard case .presentation(let prepared) = EditorPreparationOwner.prepare(request, .init()) else {
                throw Failure(stage: "toml-definition-preparation")
            }
            try need(editor.surface.present(prepared, for: generation), "toml-definition-present-current-generation")
            if let marker = example.marker {
                let offset = (document.text as NSString).range(of: marker, options: .literal).location
                let issue = prepared.outline.diagnostic
                try need(issue?.offset == offset, "toml-definition-\(index + 1)-offset-\(issue?.offset ?? -1)-expected-\(offset)")
                try need(issue?.message == example.issue && prepared.diagnostics?.issues.first == issue,
                    "toml-definition-\(index + 1)-diagnostic")
                try need(!pill.isHidden && pill.title == "TOML issue", "toml-definition-\(index + 1)-issue-pill")
            } else {
                try need(prepared.outline.availability == .ready && prepared.outline.diagnostic == nil && pill.isHidden,
                    "toml-definition-valid-implicit-parents-inline-and-array-tables")
            }
            try need(prepared.value.encoded == document.encoded, "toml-definition-check-keeps-draft-bytes")
        }
        let wide = "inline = { " + (0..<513).map { "k\($0) = 1" }.joined(separator: ", ") + " }"
        let document = try TextDocumentValue.original(Data(wide.utf8))
        let request = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: editor.surface.generation,
            text: document.text, format: document.format, language: .toml)
        guard case .presentation(let partial) = EditorPreparationOwner.prepare(request, .init()) else {
            throw Failure(stage: "toml-definition-budget-preparation")
        }
        try need(partial.outline.availability == .limited && partial.outline.diagnostic == nil, "toml-definition-explicit-partial-results")

        let lockfile = """
        version = 4
        [[package]]
        name = "example"
        version = '1.2.0' # pinned
        [[package]]
        version = "2.0.0+local"
        name = 'example'
        [package.metadata]
        name = "ignored"
        version = "9.0.0"
        [[package]]
        name = "without-version"
        [package.metadata]
        version = "9.0.0"
        """
        let pinned = try TextDocumentValue.original(Data(lockfile.utf8))
        let lockRequest = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: editor.surface.generation,
            text: pinned.text, format: pinned.format, language: .toml, options: .init(documentPreview: .toml))
        guard case .presentation(let packageOutline) = EditorPreparationOwner.prepare(lockRequest, .init()),
              case .document(let blocks)? = packageOutline.documentPreview?.value else {
            throw Failure(stage: "toml-lockfile-structure")
        }
        let labels = packageOutline.outline.entries.filter { $0.kind == .heading && $0.title == "package" }
        try need(labels.map(\.displayTitle) == ["example 1.2.0", "example 2.0.0+local", "package"]
            && labels.map(\.line) == [2, 5, 11] && packageOutline.outline.diagnostic == nil,
            "toml-lockfile-package-labels-and-current-header-anchors")
        let headingBlock = blocks.first { $0.sourceOffset == labels[0].offset }
        try need(headingBlock?.spans.map(\.text) == ["[[package]]", "  example 1.2.0"]
            && packageOutline.value.encoded == pinned.encoded, "toml-lockfile-structure-preserves-source")
    }

    private static func verifyRemoveDuplicateLinesModel() throws {
        let composed = "é", decomposed = "e\u{0301}"
        let repeated = "🧭\nNorth\n\n\(composed)\n🧭\nnorth\nNorth \n\(decomposed)\n\nNorth\n"
        let draft = "Outside\n" + repeated + "North\nOutside\n"
        let selected = (draft as NSString).range(of: repeated)
        let remaining = "🧭\nNorth\n\n\(composed)\nnorth\nNorth \n\(decomposed)\n"
        guard case .replace(let edit) = EditorLineCommands.plan(.removeDuplicateLines, text: draft,
            selection: selected, maximumBytes: 1024) else { throw Failure(stage: "deduplicate-plans-replacement") }
        let changed = (draft as NSString).replacingCharacters(in: edit.range, with: edit.text)
        try need(same(changed, "Outside\n" + remaining + "North\nOutside\n") && edit.range == selected
            && edit.selection == .init(location: selected.location, length: remaining.utf16.count),
            "deduplicate-preserves-exact-UTF16-order-and-surroundings")
        let tail = "north\nnorth"
        try need(EditorLineCommands.plan(.removeDuplicateLines, text: tail, selection: r(0, tail.utf16.count), maximumBytes: 32)
            == .replace(.init(range: r(0, tail.utf16.count), text: "north", selection: r(0, 5))),
            "deduplicate-preserves-no-final-newline")
        try need(EditorLineCommands.plan(.removeDuplicateLines, text: draft, selection: r(0), maximumBytes: 1024) == .unchanged
            && EditorLineCommands.plan(.removeDuplicateLines, text: remaining, selection: r(0, remaining.utf16.count), maximumBytes: 1024) == .unchanged,
            "deduplicate-caret-or-distinct-lines-unchanged")
        try need(EditorLineCommands.plan(.removeDuplicateLines, text: draft, selection: selected, maximumBytes: 1) == .refused(.tooLarge),
            "deduplicate-keeps-editor-bounds")
    }

    private static func verifyIndentationConversion() throws {
        let draft = "head\n \tprefix 🧭\tcontent\n      body\n\tend"
        let input = draft as NSString
        let caret = input.range(of: "🧭").location
        guard case .replace(let spaces) = EditorLineCommands.plan(.convertIndentation(.spaces, width: 4),
            text: draft, selection: r(caret), maximumBytes: 1024) else { throw Failure(stage: "expand-indentation") }
        let expanded = input.replacingCharacters(in: spaces.range, with: spaces.text)
        try need(expanded == "head\n    prefix 🧭\tcontent\n      body\n    end"
            && spaces.selection == r((expanded as NSString).range(of: "🧭").location), "expand-visual-columns-and-caret")
        let chosen = input.range(of: "body")
        guard case .replace(let tabs) = EditorLineCommands.plan(.convertIndentation(.tabs, width: 4),
            text: draft, selection: chosen, maximumBytes: 1024) else { throw Failure(stage: "compress-indentation") }
        let compressed = input.replacingCharacters(in: tabs.range, with: tabs.text) as NSString
        try need(compressed as String == "head\n \tprefix 🧭\tcontent\n\t  body\n\tend"
            && compressed.substring(with: tabs.selection) == "body", "convert-only-touched-lines-and-keep-selection")
        let indentationOnly = EditorLineCommands.plan(.convertIndentation(.tabs, width: 4),
            text: "    a", selection: r(1, 2), maximumBytes: 1024)
        try need(indentationOnly == .replace(.init(range: r(0, 5), text: "\ta", selection: r(0, 1))), "round-selection-across-compressed-tab")
        try need(EditorLineCommands.plan(.convertIndentation(.spaces, width: 8), text: "\ta", selection: r(0), maximumBytes: 2)
            == .refused(.tooLarge), "refuse-expansion-over-document-limit")
        let encoded = try TextDocumentValue.edited(expanded, format: .init(bom: false, lineEnding: .crlf))
        try need(encoded.encoded == Data(expanded.replacingOccurrences(of: "\n", with: "\r\n").utf8), "retain-encoded-line-endings")
        let python = "def banner():\n    return '''Heading\n    Exact 🧭\n    '''\n    # Keep this line editable\n"
        let literal = (python as NSString).range(of: "    Exact 🧭")
        let pythonCommand = EditorLineCommand.convertIndentation(.tabs, width: 4, language: .python)
        try need(EditorLineCommands.plan(pythonCommand, text: python, selection: literal, maximumBytes: 1024) == .unchanged,
            "conversion-does-not-rewrite-a-selected-string-body")
        guard case .replace(let pythonEdit) = EditorLineCommands.plan(pythonCommand, text: python, selection: r(literal.location), maximumBytes: 1024)
        else { throw Failure(stage: "conversion-python-around-literal") }
        let converted = (python as NSString).replacingCharacters(in: pythonEdit.range, with: pythonEdit.text) as NSString
        try need(converted as String == "def banner():\n\treturn '''Heading\n    Exact 🧭\n    '''\n\t# Keep this line editable\n"
            && pythonEdit.selection.location == converted.range(of: "    Exact 🧭").location,
            "convert-code-around-triple-quoted-source-and-keep-caret")
        let backtick = String(UnicodeScalar(96))
        let go = "func message() string {\n\treturn " + backtick + "\n\tLiteral data\n\t" + backtick + "\n}\n"
        guard case .replace(let goEdit) = EditorLineCommands.plan(.convertIndentation(.spaces, width: 4, language: .go),
            text: go, selection: r(0), maximumBytes: 1024) else { throw Failure(stage: "conversion-go-around-raw-string") }
        try need(goEdit.text == go.replacingOccurrences(of: "\treturn", with: "    return"),
            "conversion-keeps-Go-raw-string-bytes")
        let deep = "\tlet value = 3\n" + String(repeating: "/* ", count: TextSyntax.maximumCommentNesting + 1)
        try need(EditorLineCommands.plan(.convertIndentation(.spaces, width: 4, language: .swift),
            text: deep, selection: r(0), maximumBytes: 1024) == .refused(.indentationLiteralContext),
            "conversion-waits-for-checked-string-boundaries")
    }

    private static func verifyToolchainSyntaxChecks() async throws {
        let python = EditorToolchainSyntaxCheck.python
        let valid = String(repeating: "# generated text for the bounded stdin reader\n", count: 1300) + """
        class Renderer:
            def render(self):
                return 'preview'
        raise RuntimeError('syntax check must never run this draft')
        """
        guard case .checked(let good, let version?, false) = await python.tool.check(valid), good.isEmpty,
              version.hasPrefix("3.") else { throw Failure(stage: "compile-python-without-executing") }
        let invalid = "class Renderer:\n    def render(self)\n        return 'preview'\n"
        guard case .checked(let pythonIssues, let invalidVersion?, false) = await python.tool.check(invalid),
              let issue = pythonIssues.first else { throw Failure(stage: "report-python-function-syntax") }
        let pythonLocation = python.diagnostic(issue, in: invalid, lines: .init(invalid))
        try need(pythonLocation?.line == 2 && invalidVersion == version, "pin-python-issue-to-class-method")
        let outsideFunction = await python.tool.check("return 1\n")
        guard case .checked(let outside, _, _) = outsideFunction, !outside.isEmpty else {
            throw Failure(stage: "check-python-scope-not-just-ast")
        }

        let swift = EditorToolchainSyntaxCheck.swift
        let swiftDraft = "let prefix = \"🧭\"; let result = )\n"
        guard case .checked(let swiftIssues, nil, _) = await swift.tool.check(swiftDraft) else {
            throw Failure(stage: "parse-with-the-installed-swift-tool")
        }
        let locations = swiftIssues.compactMap { swift.diagnostic($0, in: swiftDraft, lines: .init(swiftDraft)) }
        try need(locations.contains(where: { $0.offset == (swiftDraft as NSString).range(of: ")").location }),
                 "map-swift-byte-column-past-a-surrogate-pair")
        let swiftRegex = "let expression = /a{2,3}/\n"
        guard case .checked(let swift5, nil, false) = await swift.tool.check(swiftRegex, swiftLanguageMode: .swift5),
              swift5.first?.line == 1,
              case .checked([], nil, false) = await swift.tool.check(swiftRegex, swiftLanguageMode: .swift6) else {
            throw Failure(stage: "Check the same Swift draft in two language modes")
        }
        try need(await python.tool.check(swiftRegex, swiftLanguageMode: .swift6) == .unavailable,
            "A Swift language mode cannot reach the Python interpreter")

        let bash = EditorToolchainSyntaxCheck.bash
        let validScript = "function greet() { printf '%s\\n' ready; }\nexit 91\n"
        try need(await bash.tool.check(validScript) == .checked(issues: [], version: nil, more: false), "parse-bash-without-running-commands")
        let unexpectedToken = "function greet() {\n  echo )\n}\n"
        guard case .checked(let bashIssues, nil, false) = await bash.tool.check(unexpectedToken),
              let bashIssue = bashIssues.first, bashIssues.count == 1 else { throw Failure(stage: "parse-only-bash-diagnostics") }
        try need(bash.diagnostic(bashIssue, in: unexpectedToken, lines: .init(unexpectedToken))?.line == 2,
                 "navigate-to-bash-error-line")
        let unfinished = "if true; then"
        guard case .checked(let endIssues, nil, false) = await bash.tool.check(unfinished),
              let endIssue = endIssues.first else { throw Failure(stage: "check-bash-without-trailing-newline") }
        try need(bash.diagnostic(endIssue, in: unfinished, lines: .init(unfinished))?.offset == unfinished.utf16.count,
                 "pin-bash-end-of-file-to-last-caret")
        let overLimit = await python.tool.check(String(repeating: "x", count: LocalEditorSyntaxTool.maximumBytes + 1))
        try need(overLimit == .tooLarge, "reject-above-toolchain-buffer-limit")
    }

    private static func verifyPythonGrammarCheck() async throws {
        let draft = "value = 1\nresult = f\"{value=}\"\nraise RuntimeError('do not execute')\n"
        let python = LocalEditorSyntaxTool.python
        guard case .checked(let old, let runtime?, false) = await python.check(draft, pythonGrammar: .python37),
              old.first?.line == 2,
              case .checked([], runtime, false) = await python.check(draft, pythonGrammar: .python38),
              case .checked([], runtime, false) = await python.check(draft),
              let minor = runtime.split(separator: ".").dropFirst().first.flatMap({ Int($0) }) else {
            throw Failure(stage: "Different result for the Python 3.7 and 3.8 grammars with the same tool")
        }
        guard case .checked(let issues, runtime, false) = await python.check("return 1\n", pythonGrammar: .python38),
              issues.first?.line == 1 else { throw Failure(stage: "Keep Python's scope check after grammar parse") }
        if minor < 14 {
            try need(await python.check(draft, pythonGrammar: .python314) == .unsupportedPythonGrammar,
                "A too-new grammar has its own availability result")
        }
        try need(await LocalEditorSyntaxTool.swift.check(draft, pythonGrammar: .python38) == .unavailable,
            "Python grammar selection cannot reach another compiler")
    }

    private static func verifyZshDraftChecks() async throws {
        let zsh = EditorToolchainSyntaxCheck.zsh
        let script = "#!/usr/bin/env -S zsh -f\narray=(one two)\nvalue=${(j: :)array}\nexit 91\n"
        try need(EditorToolchainSyntaxCheck.shellParser(filename: "Run", text: script) == zsh
            && EditorToolchainSyntaxCheck.shellParser(filename: "Run.ZSH", text: "") == zsh
            && EditorToolchainSyntaxCheck.shellParser(filename: ".zlogout", text: "") == zsh
            && EditorOpeningSupport.syntax(forFilename: ".zlogout") == .shell,
            "Zsh source and profiles choose the installed Zsh parser")
        try need(EditorToolchainSyntaxCheck.shellParser(filename: "run.zsh", text: "#!/bin/bash\n") == .bash,
            "An explicit Bash shebang uses the Bash checker")
        try need(await zsh.tool.check(script) == .checked(issues: [], version: nil, more: false), "Parse Zsh-specific syntax without running it")
        let invalid = "print '🧭'\nfunction run() {\n  print )\n}\n"
        guard case .checked(let issues, nil, false) = await zsh.tool.check(invalid), let issue = issues.first
        else { throw Failure(stage: "Report the Zsh parse error") }
        let lines = EditorLineIndex(invalid)
        try need(zsh.diagnostic(issue, in: invalid, lines: lines)?.offset == lines.start(ofLine: 3), "Pin the source line from the stdin descriptor")
        let incomplete = "echo ok\ncase a in\n"
        guard case .checked(let unfinished, nil, false) = await zsh.tool.check(incomplete), let last = unfinished.first
        else { throw Failure(stage: "Report incomplete Zsh input") }
        try need(zsh.diagnostic(last, in: incomplete, lines: .init(incomplete))?.offset == incomplete.utf16.count,
            "Pin the unexpected end to the last caret")
    }

    private static func verifyJavaScriptDraftChecks() async throws {
        let script = EditorToolchainSyntaxCheck.javaScript
        let valid = "class Preview { render() { return 1; } }\nthrow new Error('must never run');\n"
        try need(await script.tool.check(valid) == .checked(issues: [], version: nil, more: false), "check-script-without-executing")
        let invalid = "const sample = '🧭';\u{2028}const invalid = );\n"
        guard case .checked(let issues, nil, false) = await script.tool.check(invalid), let issue = issues.first,
              issues.count == 1, issue.line == 2 else { throw Failure(stage: "parse-only-javascript-diagnostic") }
        try need(script.diagnostic(issue, in: invalid, lines: .init(invalid))?.offset == (invalid as NSString).range(of: "const invalid").location,
            "pin-javascript-line-after-unicode-line-break")
        let unfinished = "const settings = {\n    value: "
        guard case .checked(let endIssues, nil, false) = await script.tool.check(unfinished), let end = endIssues.first
        else { throw Failure(stage: "find-incomplete-javascript-draft") }
        try need(script.diagnostic(end, in: unfinished, lines: .init(unfinished))?.offset == unfinished.utf16.count,
            "pin-unfinished-script-to-last-caret")
        let modules = await script.tool.check("import result from './unopened.js';\n")
        guard case .checked(let moduleIssues, nil, false) = modules, !moduleIssues.isEmpty
        else { throw Failure(stage: "the-script-parser-does-not-admit-a-module") }
        let module = EditorToolchainSyntaxCheck.javaScriptModule
        try need(await module.tool.check("export const value = 1;") == .unavailable,
                 "module checking requires an explicitly chosen tool")
        let cloudTool = URL(fileURLWithPath: "/CloudStorage/Generated/node")
        try need(await module.tool.check("export const value = 1;", selectedNode: cloudTool) == .unavailable,
                 "the module checker refuses a synced executable before access")
        let common = EditorToolchainSyntaxCheck.javaScriptCommonJS
        let typed = EditorToolchainSyntaxCheck.typeScriptCommonJS
        try need(EditorToolchainSyntaxCheck.scriptParser(for: .javascript, filename: "Tool.cjs") == common
            && EditorToolchainSyntaxCheck.scriptParser(for: .typescript, filename: "Tool.CTS") == typed
            && EditorToolchainSyntaxCheck.scriptParser(for: .javascript, filename: "Tool.mjs") == module
            && EditorToolchainSyntaxCheck.scriptParser(for: .typescript, filename: "Tool.mts") == .typeScriptModule
            && EditorToolchainSyntaxCheck.scriptParser(for: .typescript, filename: "Component.tsx") == nil,
            "The editor selects CommonJS syntax by the exact draft suffix")
        let missingTool = await common.tool.check("return 1;")
        let cloudExecutable = await typed.tool.check("return 1;", selectedNode: cloudTool)
        try need(missingTool == .unavailable && cloudExecutable == .unavailable,
            "CommonJS checks require a selected eligible local Node installation")
    }

    private static func verifyRubyDraftChecks() async throws {
        let ruby = EditorToolchainSyntaxCheck.ruby
        let valid = """
        #!/usr/bin/ruby -r traverse-editor-generated-never-load
        BEGIN { abort 'must never run' }
        class Example
          def content
            raise 'must never evaluate'
          end
        end
        """
        guard case .checked(let clean, let version?, false) = await ruby.tool.check(valid), clean.isEmpty
        else { throw Failure(stage: "compile-ruby-without-running-its-shebang-or-begin-block") }
        let invalid = "class Example\n  def render(\n    value = )\n  end\nend\n"
        guard case .checked(let issues, let invalidVersion?, false) = await ruby.tool.check(invalid),
              let issue = issues.first, issues.count == 1 else { throw Failure(stage: "report-ruby-syntax") }
        try need(invalidVersion == version && ruby.diagnostic(issue, in: invalid, lines: .init(invalid))?.line == 3,
            "navigate-to-the-ruby-syntax-line")
    }

    private static func verifyClangDraftChecks(in root: URL) async throws {
        let canary = root.appendingPathComponent("Unopened Editor Header.h")
        try Data("#error generated header contents were opened\n".utf8).write(to: canary, options: .withoutOverwriting)
        let c = EditorToolchainSyntaxCheck.c
        let standalone = """
        #if __has_include("\(canary.path)")
        #error The compiler can see files beside the draft
        #endif
        int check(int value) { return value + 1; }
        """
        try need(await c.tool.check(standalone) == .checked(issues: [], version: nil, more: false),
                 "clang-uses-the-draft-without-enumerating-real-headers")
        let use = "#include \"\(canary.path)\"\n"
        guard case .checked(let issues, nil, false) = await c.tool.check(use), issues.count == 1,
              issues.first?.message.contains("file not found") == true else { throw Failure(stage: "clang-cannot-read-generated-header") }

        let withFix = "int café = 1\nint spare;\n"
        guard case .checked(let fixIssues, nil, false) = await c.tool.check(withFix), let fix = fixIssues.first?.fix,
              let edit = c.replacement(for: fix, in: withFix, lines: .init(withFix)) else {
            throw Failure(stage: "Clang supplies the single checked edit")
        }
        try need(fixIssues.count == 1 && edit.range == r("int café = 1".utf16.count) && edit.text == ";",
            "Map Clang's UTF-8 byte column past the Unicode identifier")
        let redirected = "#line 300 \"generated-remap.c\"\n" + withFix
        guard case .checked(let redirectedIssues, nil, false) = await c.tool.check(redirected),
              redirectedIssues.count == 1, redirectedIssues.first?.line == 2, redirectedIssues.first?.fix == nil else {
            throw Failure(stage: "Never apply a compiler edit naming another file")
        }
        let two = "int first = 1\nint second = 2\nint spare;\n"
        guard case .checked(let ambiguous, nil, false) = await c.tool.check(two), ambiguous.count == 2,
              ambiguous.allSatisfy({ $0.fix == nil }) else { throw Failure(stage: "Leave multiple compiler edits as diagnostics") }

        let remapped = "#line 900 \"generated-remapping.cpp\"\nint probe() { return; }\n"
        let cpp = EditorToolchainSyntaxCheck.cpp
        guard case .checked(let diagnostics, nil, false) = await cpp.tool.check(remapped), let issue = diagnostics.first else {
            throw Failure(stage: "clang-reports-a-draft-error")
        }
        try need(cpp.diagnostic(issue, in: remapped, lines: .init(remapped))?.line == 2,
                 "clang-jumps-to-real-draft-line-even-with-a-line-directive")
        let templated = "template<class T> constexpr T twice(T value) { return value + value; }\nstatic_assert(twice(3) == 6);\n"
        try need(await cpp.tool.check(templated) == .checked(issues: [], version: nil, more: false), "check-standalone-cpp-template")
        let cMode = "#if __STDC_VERSION__ != 201112L\n#error Select C11\n#endif\nint value;\n"
        try need(await c.tool.check(cMode, clangStandard: .c11) == .checked(issues: [], version: nil, more: false)
            && c.tool.clangStandards == [.c11, .c17, .c23] && cpp.tool.clangStandards == [.cpp17, .cpp20, .cpp23],
            "C and C++ checks expose only their own supported modes")
        let foreignMode = await c.tool.check(cMode, clangStandard: .cpp17)
        try need(foreignMode == .unavailable, "A C check refuses a C++ mode")
        let cppMode = "template<class T> concept Checked = sizeof(T) > 0;\n"
        guard case .checked(let oldMode, nil, false) = await cpp.tool.check(cppMode, clangStandard: .cpp17), !oldMode.isEmpty,
              case .checked(let newMode, nil, false) = await cpp.tool.check(cppMode, clangStandard: .cpp20), newMode.isEmpty else {
            throw Failure(stage: "C++20 concepts are checked in the selected compiler mode")
        }

        let objective = EditorToolchainSyntaxCheck.objectiveC
        let objectiveCPP = EditorToolchainSyntaxCheck.objectiveCPP
        let classBody = """
        __attribute__((objc_root_class))
        @interface Example
        - (int)count;
        @end
        @implementation Example
        - (int)count { int (^add)(int) = ^(int x) { return x + 1; }; return add(4); }
        @end
        """
        try need(await objective.tool.check(classBody) == .checked(issues: [], version: nil, more: false),
            "check-a-standalone-objective-c-method-and-block")
        let mixed = classBody + "\n" + templated + "int run(Example *example) { return twice([example count]); }\n"
        try need(await objectiveCPP.tool.check(mixed) == .checked(issues: [], version: nil, more: false),
            "check-objective-cpp-templates-and-message-sends")
        let badMethod = classBody.replacingOccurrences(of: "return add(4);", with: "return ;")
        guard case .checked(let methodIssues, nil, false) = await objective.tool.check(badMethod),
              methodIssues.contains(where: { objective.diagnostic($0, in: badMethod, lines: .init(badMethod))?.line == 6 }) else {
            throw Failure(stage: "jump-to-an-objective-c-method-diagnostic")
        }
        let forbidden = "#import \"\(canary.path)\"\n"
        guard case .checked(let importIssues, nil, false) = await objectiveCPP.tool.check(forbidden),
              importIssues.count == 1, importIssues.first?.message.contains("file not found") == true else {
            throw Failure(stage: "objective-cpp-cannot-read-a-generated-header")
        }
    }

    private static func verifyModuleMapModel() throws {
        let text = """
        /* module Commented { } */
        framework module Canvas [system] {
          umbrella header "Literal module Fake.h"
          explicit module Helpers {
            textual header "Helpers.h"
            export *
          }
          module * { export * }
        }
        extern module CanvasExtras.Test "Extra.modulemap"
        """
        let source = text as NSString
        let syntax = TextSyntax.color(text, language: .moduleMap)
        guard case .tokens(let tokens) = syntax else { throw Failure(stage: "module-map-tokenization") }
        let outline = EditorDocumentOutline.prepare(text: text, syntax: syntax, language: .moduleMap, lines: .init(text), cancelled: { false })
        try need(outline.availability == .ready && outline.entries.map(\.title) == ["Canvas", "Helpers", "CanvasExtras.Test"]
            && outline.entries.map(\.depth) == [0, 1, 0] && outline.scopes.count == 2,
            "recognize-named-extern-framework-and-nested-modules")
        let caret = source.range(of: "export *").location
        try need(outline.scope(containing: .init(location: caret, length: 0))?.entry.title == "Helpers"
            && tokens.contains { $0.kind == .string && source.substring(with: $0.range) == "\"Helpers.h\"" },
            "bind-the-module-body-and-keep-header-paths-literal")
        let incomplete = "module Draft {"
        let prior = EditorDocumentOutline.prepare(text: incomplete, syntax: TextSyntax.color(incomplete, language: .moduleMap),
            language: .moduleMap, lines: .init(incomplete), cancelled: { false })
        try need(prior.availability == .limited && prior.entries.map(\.title) == ["Draft"] && prior.scopes.isEmpty,
                 "keep-the-named-row-without-a-closed-module-scope")
        try need(EditorOpeningSupport.syntax(forFilename: "Foundation.modulemap") == .moduleMap
            && EditorOpeningSupport.syntax(forFilename: "arm64-apple-macos.private.swiftinterface") == .swift
            && EditorOpeningSupport.syntax(forFilename: "Package.resolved") == .json
            && EditorOpeningSupport.syntax(forFilename: "Unrelated.resolved") == .plain,
            "recognize-only-the-intended-saved-project-formats")
    }

    private static func verifyOpeningChoiceStorage(in root: URL) async throws {
        let file = root.appendingPathComponent("generated-opening-choices.json")
        let settings = BrowserSettings(persist: true, persistenceFile: file)
        var choices = settings.editorPreferences
        for format in EditorOpeningSupport.fileTypes {
            try choices.setTarget(format.recommendedOpening, forExtension: format.fileExtension)
        }
        try need(settings.updateEditorPreferences(choices), "complete-opening-catalog-fits-the-saved-preferences-file")
        await settings.drainPreferencesForVerification()
        let saved = try await Task.detached { try Data(contentsOf: file) }.value
        let restored = BrowserSettings(persist: false, restoredData: saved)
        try need(restored.editorPreferences == choices, "complete-opening-catalog-restores-existing-preferences")

        var tooLarge = choices
        let longFolder = Array(repeating: String(repeating: "a", count: 85), count: 60).joined(separator: "/")
        let application = root.appendingPathComponent(longFolder).appendingPathComponent("Generated.app")
        for index in 0..<32 {
            try tooLarge.setTarget(.externalApplication(application), forExtension: "long-path-\(index)")
        }
        try need(tooLarge.isValid && !settings.updateEditorPreferences(tooLarge) && settings.editorPreferences == choices,
            "byte-limit-refuses-without-changing-the-effective-opening-choices")
        await settings.drainPreferencesForVerification()
        let preserved = try await Task.detached { try Data(contentsOf: file) }.value
        try need(preserved == saved, "over-size-opening-choices-preserve-the-saved-file")
    }

    static func run() async {
        let process = ProcessInfo.processInfo
        let activity = process.beginActivity(options: .automaticTerminationDisabled, reason: "Generated native editor checks")
        var root: URL?, context: Context?, failure: String?
        let causalOnly = process.arguments.contains("--line-command-causal-focus-only")
        let typingOnly = process.arguments.contains("--editor-typing-only")
        let caseSelectors = process.arguments.indices.filter { process.arguments[$0] == "--editor-case" }
        let requested = caseSelectors.compactMap { process.arguments.dropFirst($0 + 1).first }
        let requestedCases = Set(requested)
        let modelChecks: [String: () async throws -> Void] = ["yaml-reference-model": verifyYAMLReferenceModel,
            "opening-choice-storage-model": {
                guard let root else { throw Failure(stage: "No scoped preferences fixture") }
                try await verifyOpeningChoiceStorage(in: root)
            },
            "indentation-conversion-model": verifyIndentationConversion,
            "toolchain-syntax-model": verifyToolchainSyntaxChecks,
            "python-grammar-model": verifyPythonGrammarCheck,
            "zsh-draft-syntax-model": verifyZshDraftChecks,
            "javascript-draft-syntax-model": verifyJavaScriptDraftChecks,
            "ruby-draft-syntax-model": verifyRubyDraftChecks,
            "clang-draft-syntax-model": {
                guard let root else { throw Failure(stage: "No scoped Clang fixture") }
                try await verifyClangDraftChecks(in: root)
            },
            "module-map-model": verifyModuleMapModel,
            "yaml-local-reference-model": verifyYAMLLocalReferences,
            "yaml-block-keys-model": verifyYAMLBlockKeys,
            "starlark-syntax-model": verifyStarlarkModel,
            "bazel-target-model": verifyBazelTargetNavigation,
            "swift-call-parameters-model": verifyCallParameterModel, "go-call-parameters-model": verifyGoCallParameterModel,
            "rust-call-parameters-model": verifyRustCallParameterModel,
            "java-call-parameters-model": verifyJavaCallParameterModel,
            "kotlin-argument-template-model": verifyKotlinArgumentTemplateModel,
            "dart-call-arguments-model": verifyDartCallArgumentsModel,
            "csharp-call-parameters-model": verifyCSharpCallParameterModel,
            "c-family-call-parameters-model": verifyCFamilyCallParameterModel,
            "javascript-call-parameters-model": verifyJavaScriptCallParameterModel,
            "delimited-column-move-model": verifyDelimitedColumnMoveModel,
            "delimited-column-edit-model": verifyDelimitedColumnEditModel,
            "delimited-heading-model": verifyDelimitedHeadingModel,
            "delimited-cell-matches-model": verifyDelimitedCellMatchesModel, "delimited-row-edit-model": verifyDelimitedRowEditModel,
            "json-repeated-property-model": verifyJSONRepeatedPropertyModel,
            "json5-syntax-model": verifyJSON5SyntaxModel,
            "swift-argument-template-model": verifySwiftArgumentTemplateModel,
            "python-argument-template-model": verifyPythonArgumentTemplateModel,
            "python-type-alias-model": verifyPythonTypeAliasModel,
            "python-docstring-model": verifyPythonDocstringModel,
            "python-receiver-declaration-model": verifyPythonReceiverDeclarationModel,
            "code-name-search-model": verifyCodeNameSearchModel,
            "markdown-heading-link-model": verifyMarkdownHeadingLinkModel, "html-fragment-model": verifyHTMLFragmentModel,
            "markdown-fenced-content-detection-model": verifyFencedContentDetection,
            "css-custom-property-model": verifyCSSCustomPropertyModel, "xml-xpath-model": verifyXMLElementXPathModel,
            "xml-references-model": verifyXMLElementReferencesModel, "xml-project-outline-model": verifyXMLProjectOutlineModel,
            "component-syntax-model": verifyComponentSyntaxModel, "zig-syntax-model": verifyZigSyntaxModel,
            "toml-key-path-model": verifyTOMLKeyPathModel,
            "toml-definition-diagnostics-model": verifyTOMLDefinitionDiagnostics, "hcl-reference-model": verifyHCLReferenceModel, "nix-syntax-model": verifyNixSyntaxModel,
            "document-statistics-model": verifyDocumentStatisticsModel,
            "editorconfig-model": verifyEditorConfigModel, "ruby-syntax-model": verifyRubySyntaxModel,
            "gdscript-model": verifyGDScriptModel,
            "perl-syntax-model": verifyPerlSyntaxModel,
            "dart-syntax-model": verifyDartSyntaxModel, "lua-syntax-model": verifyLuaSyntaxModel,
            "dart-lua-code-names-model": verifyDartAndLuaCodeNames,
            "lua-call-parameters": verifyLuaCallParameters,
            "elixir-syntax-model": verifyElixirSyntaxModel, "elixir-call-parameters": verifyElixirCallParameters,
            "csharp-syntax-model": verifyCSharpSyntaxModel,
            "powershell-syntax-model": verifyPowerShellSyntaxModel, "fsharp-syntax-model": verifyFSharpSyntaxModel,
            "haskell-syntax-model": verifyHaskellSyntaxModel,
            "ocaml-syntax-model": verifyOCamlSyntaxModel, "latex-syntax-model": verifyLaTeXSyntaxModel,
            "bibtex-syntax-model": verifyBibTeXSyntaxModel, "prose-markup-model": verifyProseMarkupModel,
            "gettext-syntax-model": verifyGettextSyntaxModel, "php-syntax-model": verifyPHPSyntaxModel,
            "ssh-config-model": verifySSHConfigSyntaxModel, "systemd-unit-model": verifySystemdUnitSyntaxModel,
            "desktop-entry-model": verifyDesktopEntrySyntaxModel, "git-config-model": verifyGitConfigSyntaxModel,
            "java-properties-model": verifyJavaPropertiesModel,
            "http-request-model": verifyHTTPRequestSyntaxModel, "hurl-model": verifyHurlSyntaxModel, "dotenv-model": verifyDotEnvSyntaxModel,
            "dotenv-reference-model": verifyDotEnvReferenceModel,
            "makefile-navigation-model": verifyMakefileNavigationModel,
            "json-pointer-references-model": verifyJSONPointerReferenceModel,
            "protobuf-reference-model": verifyProtobufReferenceModel,
            "nushell-syntax-model": verifyNushellSyntaxModel,
            "groovy-syntax-model": verifyGroovySyntaxModel,
            "scala-syntax-model": verifyScalaSyntaxModel,
            "clojure-syntax-model": verifyClojureSyntaxModel,
            "gherkin-syntax-model": verifyGherkinSyntaxModel,
            "nginx-model": verifyNginxSyntaxModel, "r-syntax-model": verifyRSyntaxModel, "julia-syntax-model": verifyJuliaSyntaxModel,
            "notebook-source-model": verifyNotebookSourceModel, "typst-syntax-model": verifyTypstSyntaxModel,
            "fish-syntax-model": verifyFishSyntaxModel, "cue-syntax-model": verifyCUESyntaxModel,
            "pkl-syntax-model": verifyPklSyntaxModel,
            "fortran-syntax-model": verifyFortranSyntaxModel,
            "fortran-project-declarations": {
                guard let root else { throw Failure(stage: "No scoped project fixture") }
                try await verifyFortranProjectDeclarations(in: root)
            },
            "prisma-syntax-model": verifyPrismaSyntaxModel,
            "go-manifest-model": verifyGoManifestModel,
            "go-build-constraint-model": verifyGoBuildConstraintModel,
            "go-embed-model": verifyGoEmbedModel,
            "prisma-type-reference-model": verifyPrismaTypeNavigationModel,
            "justfile-syntax-model": verifyJustfileSyntaxModel,
            "meson-syntax-model": verifyMesonSyntaxModel,
            "ninja-syntax-model": verifyNinjaSyntaxModel,
            "windows-batch-syntax-model": verifyWindowsBatchSyntaxModel,
            "webassembly-text-model": verifyWebAssemblyTextModel,
            "wgsl-syntax-model": verifyWGSLModel,
            "tcl-syntax-model": verifyTclModel,
            "system-verilog-syntax-model": verifySystemVerilogModel,
            "vhdl-syntax-model": verifyVHDLModel,
            "cmake-command-model": verifyCMakeCommandModel,
            "kdl-syntax-model": verifyKDLSyntaxModel,
            "taskfile-navigation-model": verifyTaskfileNavigationModel,
            "workflow-job-navigation-model": verifyWorkflowJobNavigationModel,
            "compose-service-navigation-model": verifyComposeServiceNavigationModel,
            "subtitle-syntax-model": verifySubtitleSyntaxModel,
            "calendar-syntax-model": verifyCalendarSyntaxModel,
            "contact-card-syntax-model": verifyContactCardSyntaxModel,
            "deduplicate-lines-model": verifyRemoveDuplicateLinesModel, "draft-change-origins-model": verifyDraftChangeOrigins,
            "docker-stage-model": verifyDockerStageModel, "sql-cte-model": verifySQLCTENavigationModel,
            "graphql-fragments-model": verifyGraphQLFragmentsModel,
            "string-catalog-variants-model": { _ = try EditorSettingsAppChecks.stringCatalogChoiceCheck() },
            "visual-studio-solution-model": { _ = try EditorSettingsAppChecks.visualStudioSolutionCheck() },
            "xcode-project-source-model": EditorSettingsAppChecks.xcodeProjectSourceCheck,
            "cargo-feature-reference-model": verifyCargoFeatureReference]
        let modelCases = requested.filter { modelChecks[$0] != nil }
        let modelOnly = !requested.isEmpty && modelCases.count == requested.count
        var modelResults: [[String: Any]] = []
        do {
            root = try await admittedRoot()
            try need(requestedCases.count == caseSelectors.count && requestedCases.allSatisfy {
                $0.range(of: #"^[a-zA-Z0-9-]{1,110}$"#, options: .regularExpression) != nil
            }, "invalid-editor-case")
            try need([causalOnly, typingOnly, !requestedCases.isEmpty].filter { $0 }.count <= 1, "editor-check-selection")
            try need(!process.arguments.contains("--offscreen") || modelOnly, "foreground-editor-case")
            isRunning = true
            for name in modelCases {
                try await modelChecks[name]?()
                modelResults.append(["case": name, "passed": true])
            }
            if modelOnly {
                try need(!NSApp.windows.contains(where: \.isVisible), "model-check-has-no-visible-windows")
            } else {
                let c = try Context(evidenceDirectory: root?.appendingPathComponent("evidence"), focusedCases: requestedCases)
                context = c
                try await cases(c, causalOnly: causalOnly, typingOnly: typingOnly)
            }
        } catch { failure = (error as? Failure)?.stage ?? "scope-or-native-setup-error" }
        let clean = await context?.cleanup() ?? true
        context?.events.close()
        if let context { NSApp.mainMenu = context.originalMenu }
        let results = modelResults + (context?.results ?? [])
        let expected = !requested.isEmpty ? requested.count : causalOnly ? 1 : typingOnly ? 41 : 164
        if failure == nil, results.count != expected { failure = "native-case-count" }
        if failure == nil, !requestedCases.isEmpty, Set(results.compactMap { $0["case"] as? String }) != requestedCases {
            failure = "native-case-selection"
        }
        let passed = failure == nil && clean && (context?.events.unexpectedInputCount ?? 0) == 0
            && results.count == expected && results.allSatisfy { $0["passed"] as? Bool == true }
        let mode = if causalOnly { "focus-causal-only" } else if typingOnly { "typing-only" }
            else if requested.count > 1 { "focused-cases" } else if !requested.isEmpty { "focused-case" } else { "full-line-commands" }
        let report: [String: Any] = ["passed": passed, "mode": mode,
            "failure": failure ?? "none", "cases": results, "expectedCases": expected, "cleanup": clean,
            "generatedInMemoryOnly": context?.readProjectConfiguration != true
                && !requestedCases.contains("opening-choice-storage-model"),
            "generatedProjectConfigurationRead": context?.readProjectConfiguration == true,
            "usesGeneratedPreferencesFixture": requestedCases.contains("opening-choice-storage-model"),
            "documentFileReads": 0, "fileOperations": 0, "fileSaveCalls": 0,
            "SaveCallbacksObserved": context?.observedSaveCallbacks ?? 0,
            "formattedJSONCWindowCaptured": context?.capturedJSONC ?? false,
            "modelOnly": modelOnly, "visibleWindows": NSApp.windows.filter(\.isVisible).count,
            "unexpectedNativeInputCount": context?.events.unexpectedInputCount ?? 0,
            "systemTrashCalls": 0, "networkCalls": 0, "realKeyboardGesture": "NOT EXERCISED",
            "displayedPixelRecording": "NOT EXERCISED", "actualDocumentOwnerDirtyModel": "NOT EXERCISED"]
        var wrote = false
        if let root, let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), data.count <= 262_144 {
            wrote = (try? await Task.detached {
                try data.write(to: root.appendingPathComponent("evidence/editor-line-commands.json"), options: .withoutOverwriting)
                return true
            }.value) == true
        }
        print(passed && wrote ? "EDITOR_LINE_COMMAND_NATIVE_CHECKS_PASS" : "EDITOR_LINE_COMMAND_NATIVE_CHECKS_FAILED")
        isRunning = false
        process.endActivity(activity)
        exit(passed && wrote ? 0 : 1)
    }
}
#endif
