#if DEBUG
import AppKit
import Combine
@_spi(ApplicationOwnership) import FileOperations

/// Compose into a Root-admitted actual app verifier. Memory-only preference
/// profiles; no disk file, application launch, body read or association write.
@MainActor
enum EditorSettingsAppChecks {
    enum Failure: Error { case check(String) }
    nonisolated static let generatedSQL = #"""
        /* outer /* CREATE TYPE hidden */ notes */
        CREATE TABLE IF NOT EXISTS "Lab"."Event🧭" (id integer);
        CREATE OR REPLACE FUNCTION "Lab".current_event() RETURNS text AS $body$
          SELECT 'CREATE VIEW ignored';
          SELECT $literal$CREATE TABLE hidden;$literal$;
        $body$ LANGUAGE sql;
        SELECT E'It\'s only text; CREATE TABLE ghost (id integer);';
        create materialized view "Lab".recent_events as select * from "Lab"."Event🧭";
        CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS events_lookup ON "Lab"."Event🧭" (id);
        CREATE TYPE "Lab".status$kind AS ENUM ('ready', 'pending');
        CREATE TABLE 42;
        CREATE TABLE "Incomplete""
        """#
    nonisolated static let generatedTOML = #"""
        "root 🌱".choice = true
        [package . "public.widgets"] # note
        description = """
        [ignore.string]
        closing quotes"""""
        ports = [
          [8080, 443], # not a table
        ]
        "a=b" . enabled = true
        [[target]]
        path = 'notes#file'
        [[target]]
        path = 'other'
        """#

    private static func require(_ condition: Bool, _ label: String) throws {
        guard condition else { throw Failure.check(label) }
    }
    private static func sourceHighlightChecks() throws -> String {
        let samples: [(TextSyntaxLanguage, String, [(String, TextSyntaxToken.Kind)])] = [
            (.jsonc, "{\"🧭\" /* key */ // line\r\n: \"Orion\", \"enabled\": true, \"count\": -1.25e+2,}",
             [("\"🧭\"", .property), ("/* key */", .comment), ("// line", .comment), ("\"Orion\"", .string), ("true", .literal), ("-1.25e+2", .number)]),
            (.xml, "🧭 <item title='a>b'>&amp;<!-- keep --><![CDATA[<raw>]]></item>",
             [("item", .keyword), ("title", .property), ("'a>b'", .string), ("&amp;", .literal), ("<!-- keep -->", .comment), ("<![CDATA[<raw>]]>", .string)]),
            (.html, "<p data-label=\"Orion\">Text</p>", [("p", .keyword), ("data-label", .property), ("\"Orion\"", .string)]),
            (.markdown, "# Orion 🧭\nUse `let x = 1` and [docs](https://example.invalid).\n```swift\nlet x = 1\n```\nAfter\n",
             [("# Orion 🧭", .keyword), ("`let x = 1`", .string), ("https://example.invalid", .string), ("let x = 1", .string)]),
            (.ini, "; generated\r\nbefore: off\r\n[Clock🧭]\r\ntick = 10\r\nlabel = \"demo\"\r\n",
             [("; generated", .comment), ("[Clock🧭]", .keyword), ("tick", .property),
              ("10", .number), ("off", .literal), ("\"demo\"", .string)]),
            (.go, "package example\nvar raw = `func InsideString() { }\n\\`\n/* func InsideComment() {} */\ntype Worker struct{}\nfunc (w *Worker) Run() rune { return '🧭' }\nfunc Total[T comparable]() int { return 1 }\n",
             [("package", .keyword), ("`func InsideString() { }\n\\`", .string),
              ("/* func InsideComment() {} */", .comment), ("rune", .type), ("'🧭'", .string)])
        ]
        for (language, source, expected) in samples {
            let value = try TextDocumentValue.original(Data(source.utf8))
            guard case .tokens(let tokens) = TextSyntax.color(value, language: language) else { throw Failure.check("markup-unexpected-fallback") }
            var priorEnd = 0
            for token in tokens {
                try require(token.range.location >= priorEnd && token.range.length > 0
                    && NSMaxRange(token.range) <= value.utf16Count, "markup-ordered-utf16-ranges")
                priorEnd = NSMaxRange(token.range)
            }
            let text = value.text as NSString
            for (fragment, role) in expected {
                try require(tokens.contains { $0.kind == role && text.substring(with: $0.range) == fragment }, "markup-source-role")
            }
            if case .plain(.cancelled) = TextSyntax.color(value, language: language, cancelled: { true }) {} else {
                throw Failure.check("markup-cancel-refusal")
            }
            try require(value.encoded == Data(source.utf8), "markup-styling-changed-source")
            if language == .ini || language == .go {
                let outline = EditorDocumentOutline.prepare(text: value.text, syntax: .tokens(tokens),
                    language: language, lines: EditorLineIndex(value.text), cancelled: { false })
                if language == .ini {
                    try require(outline.entries.map(\.title) == ["before", "Clock🧭", "tick", "label"]
                        && outline.entries.map(\.depth) == [0, 0, 1, 1], "INI-section-and-key-outline")
                } else {
                    try require(outline.entries.map(\.title) == ["Worker", "Run", "Total"], "Go-type-and-function-outline")
                }
            }
        }
        let busy = try TextDocumentValue.original(Data(String(repeating: "<a b='c'/>\n", count: 14_000).utf8))
        if case .plain(.tokenBudget) = TextSyntax.color(busy, language: .xml) {} else { throw Failure.check("markup-token-budget") }
        try require(TextSyntaxLanguage.inferred(extension: "MD") == .markdown
            && TextSyntaxLanguage.inferred(extension: "htm") == .html
            && TextSyntaxLanguage.inferred(extension: "xml") == .xml
            && TextSyntaxLanguage.inferred(extension: "JSONC") == .jsonc
            && TextSyntaxLanguage.inferred(extension: "json") == .json
            && EditorOpeningSupport.syntax(forFilename: ".editorconfig") == .editorConfig
            && EditorOpeningSupport.syntax(forFilename: "worker.go") == .go
            && EditorOpeningSupport.syntax(forFilename: ".GITCONFIG") == .gitConfig
            && EditorOpeningSupport.syntax(forFilename: ".gitmodules") == .gitConfig
            && EditorOpeningSupport.syntax(forFilename: ".gitignore") == .gitIgnore
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: ".gitignore") == .gitIgnore
            && EditorOpeningSupport.syntax(forFilename: ".gitattributes") == .gitAttributes
            && EditorOpeningSupport.syntax(forFilename: ".zshrc") == .shell
            && EditorOpeningSupport.syntax(forFilename: "generated.Dockerfile") == .dockerfile,
            "source-extension-inference")
        for name in ["Cargo.lock", "uv.lock", "Pipfile"] {
            try require(EditorOpeningSupport.syntax(forFilename: name) == .toml
                && EditorOpeningSupport.inlineSourceLanguage(forFilename: name.uppercased()) == .toml
                && EditorPreferences().target(forFilename: name) == .systemDefault,
                "named-toml-files-use-the-source-tools-and-keep-default-open")
        }
        try require(EditorOpeningSupport.inlineSourceLanguage(forFilename: "other.lock") == nil,
            "unknown-lock-files-stay-out-of-automatic-source-preview")
        try require(EditorOpeningSupport.syntax(forFilename: "Pipfile.lock") == .json
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Pipfile.lock") == .json
            && !EditorPreferences().canDetectLanguage(forFilename: "Pipfile"), "Pipenv keeps distinct manifest and lockfile languages")
        var old = EditorPreferences()
        try old.setTarget(.traverse, forExtension: "lock")
        try require(old.target(forFilename: "Cargo.lock") == .traverse, "named-toml-source-changed-an-existing-opening-rule")
        for name in ["Library.csproj", "Library.fsproj", "Library.vbproj", "Native.vcxproj",
                     "Directory.Build.props", "Directory.Build.targets", "Strings.resx", "Workspace.SLNX"] {
            try require(EditorOpeningSupport.syntax(forFilename: name) == .xml
                && EditorOpeningSupport.inlineSourceLanguage(forFilename: name) == .xml
                && EditorPreferences().target(forFilename: name) == .systemDefault,
                "msbuild-project-source-preview-with-system-default-open")
        }
        return "Native source tools recognize common project files and preserve source text, default opening and bounded Unicode ranges."
    }

    static func visualStudioSolutionCheck() throws -> String {
        let solution = #"<Solution><Folder Name="/Tests/"><Project Path="Tests/Check🧭.csproj" /></Folder></Solution>"#
        let filter = #"{"solution":{"path":"Workspace.slnx","projects":["Tests/Check🧭.csproj"]}}"#
        for (filename, draft, language) in [("Workspace.slnx", solution, TextSyntaxLanguage.xml), ("Tests.SLNF", filter, .json)] {
            guard let format = EditorDocumentPreview.Format(language),
                  case .document(let rows) = EditorDocumentPreview.prepare(draft, format: format, cancelled: { false }) else {
                throw Failure.check("solution-source-structure")
            }
            try require(EditorOpeningSupport.syntax(forFilename: filename) == language
                && EditorOpeningSupport.inlineSourceLanguage(forFilename: filename) == language
                && EditorPreferences().target(forFilename: filename) == .systemDefault
                && rows.contains { row in row.sourceOffset != nil && row.spans.contains { $0.text.contains("Check🧭.csproj") } },
                "solution-files-use-existing-checked-structures")
        }
        return "Visual Studio XML solutions and JSON filters expose the written project paths and retain system-default opening."
    }

    static func xcodeProjectSourceCheck() throws {
        let cases: [(String, TextSyntaxLanguage, String, String)] = [
            ("project.xcproj", .jsonc, #"{"targets":[{"name":"Generated 🧭",},],}"#, "Generated 🧭"),
            ("Unit.xctestplan", .json, #"{"testTargets":[{"target":{"name":"Generated Tests 🧭"}}]}"#, "Generated Tests 🧭"),
            ("contents.xcworkspacedata", .xml, #"<Workspace version="1.0"><FileRef location="group:Generated🧭.xcodeproj"/></Workspace>"#,
                "Generated🧭.xcodeproj")
        ]
        for (filename, language, draft, field) in cases {
            guard let format = EditorDocumentPreview.Format(language),
                  case .document(let rows) = EditorDocumentPreview.prepare(draft, format: format, cancelled: { false }) else {
                throw Failure.check("xcode-project-source-structure")
            }
            try require(EditorOpeningSupport.syntax(forFilename: filename) == language
                && EditorOpeningSupport.inlineSourceLanguage(forFilename: filename) == language
                && EditorPreferences().target(forFilename: filename) == .systemDefault
                && rows.contains { row in row.sourceOffset != nil && row.spans.contains { $0.text.contains(field) } },
                "Xcode project, test plan and workspace tools preserve source locations and system opening")
        }
        try require(EditorOpeningSupport.inlineSourceLanguage(forFilename: "project.pbxproj") == nil
            && EditorOpeningSupport.syntax(forFilename: "project.pbxproj") == .xcodeProject
            && EditorPreferences().target(forFilename: "project.pbxproj") == .systemDefault
            && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Example.xcodeproj") == nil,
            "OpenStep project sources should keep explicit editing and system-default opening")
        let legacy = """
            // !$*UTF8*$!
            {
                objects = {
                    B00000000000000000000001 /* App */ = {
                        isa = PBXNativeTarget;
                        note = "name = Pretend; }";
                        name = "Generated 🧭";
                    };
                    B00000000000000000000002 = { isa = XCBuildConfiguration; name = Release; };
                    /* B00000000000000000000003 = { isa = PBXNativeTarget; name = Inactive; }; */
                    B00000000000000000000004 = { isa = PBXFileReference; name = File; };
                };
            }
            """
        let syntax = TextSyntax.color(legacy, language: .xcodeProject)
        let outline = EditorDocumentOutline.prepare(text: legacy, syntax: syntax, language: .xcodeProject,
            lines: .init(legacy), cancelled: { false })
        guard case .document(let rows) = EditorDocumentPreview.prepare(legacy, format: .xcodeProject, cancelled: { false }) else {
            throw Failure.check("openstep-project-structure")
        }
        let target = (legacy as NSString).range(of: "B00000000000000000000001").location
        try require(outline.availability == .ready && outline.entries.map(\.title) == ["Generated 🧭", "Release"]
            && outline.entries.first?.offset == target && rows.count == 2 && rows.first?.sourceOffset == target,
            "OpenStep targets and configurations must come from exact source objects outside comments and quoted text")
        let unfinished = String(legacy.dropLast())
        let partial = EditorDocumentOutline.prepare(text: unfinished, syntax: TextSyntax.color(unfinished, language: .xcodeProject),
            language: .xcodeProject, lines: .init(unfinished), cancelled: { false })
        try require(partial.availability == .limited && partial.entries.count == 2, "An unfinished project source claimed complete structure")
    }

    static func propertyListKeyCheck() throws -> String {
        let draft = """
            <plist version="1.0">
            <dict>
                <key>🧭 Name</key><string>First</string>
                <key>🧭 N&#97;me</key><string>Second</string>
                <key>Empty</key><dict><key>🧭 Name</key><string>Nested</string></dict>
                <key/><string>One</string>
                <key></key><string>Two</string>
            </dict>
            </plist>
            """
        guard case .checked(let issues, false) = try EditorXMLCheck.check(draft, propertyList: true) else {
            throw Failure.check("property-list-key-findings-missing")
        }
        try require(issues.map(\.line) == [4, 7] && issues.allSatisfy { $0.message.contains("already has a key") },
            "property-list-key-findings-scope")
        let ordinary = draft.replacingOccurrences(of: "<key>🧭 N&#97;me</key><string>Second</string>", with: "")
            .replacingOccurrences(of: "<key></key><string>Two</string>", with: "")
        if case .checked(let good, false) = try EditorXMLCheck.check(ordinary, propertyList: true) {
            try require(good.isEmpty, "property-list-nested-key-marked-as-duplicate")
        } else { throw Failure.check("property-list-valid-nested-keys") }
        guard case .checked(let markup, false) = try EditorXMLCheck.check(draft), markup.isEmpty else {
            throw Failure.check("property-list-collision-rule-leaked-into-xml")
        }
        return "Property-list checks identify repeated decoded keys on their own lines and keep nested dictionaries independent."
    }

    static func propertyListBooleanCheck() throws -> String {
        let lines = [
            "<plist version=\"1.0\">", "<dict>",
            "  <!-- Keep this <true/> untouched. -->",
            "  <key>🧭 Enabled</key><true />",
            "  <key>Other</key><false></false>",
            "  <key>Label</key><string>false</string>",
            "</dict>", "</plist>"
        ]
        let original = try TextDocumentValue.original(Data(lines.joined(separator: "\r\n").utf8))
        guard case .document(let blocks)? = EditorDocumentPreview.prepare(original.text, format: .propertyList, cancelled: { false }),
              blocks.compactMap(\.propertyListBoolean).count == 2 else { throw Failure.check("property-list-boolean-projection") }
        let editor = NativeTextEditorWindow(displayName: "Generated.xcprivacy", installChrome: { _ in })
        defer { editor.finishClose() }
        editor.selectLanguage(.xml)
        let surface = editor.surface
        surface.install(original)
        let pane = EditorDocumentPreviewPane(format: .propertyList, palette: EditorPreferences().palette)
        for (index, old, changed, expectedAction) in [
            (3, "<true />", "<false />", "Set to False"),
            (4, "<false></false>", "<true></true>", "Set to True")
        ] {
            let generation = surface.generation
            pane.present(.document(blocks), for: generation)
            let line = index + 1
            guard pane.reveal(sourceLine: line, sourceOffset: blocks.first(where: { $0.sourceLine == line })?.sourceOffset, generation: generation),
                  let target = pane.structure?.selectedPropertyListBoolean, target.action == expectedAction,
                  let edit = target.replacement(in: original.text) else { throw Failure.check("property-list-boolean-exact-row") }
            var expected = lines
            expected[index] = expected[index].replacingOccurrences(of: old, with: changed)
            let value = try TextDocumentValue.edited(expected.joined(separator: "\n"), format: original.format)
            try require(surface.applyTextReplacement(edit, expecting: value, action: target.action)
                && value.encoded == Data(expected.joined(separator: "\r\n").utf8)
                && target.replacement(in: value.text) == nil, "property-list-boolean-preserves-markup-and-refuses-stale-value")
            surface.textView.undoManager?.undo()
            try require(surface.textView.string == original.text, "property-list-boolean-is-one-native-undo")
        }
        return "Property List Structure can change an exact Boolean value while preserving comments, XML spacing, and the original text through one Undo."
    }

    static func tomlStructureCheck() async throws -> String {
        let draft = generatedTOML
        let token = UUID()
        guard case .document(let blocks)? = EditorDocumentPreview.prepare(draft, format: .toml, cancelled: { false }) else {
            throw Failure.check("toml-structure-unavailable")
        }
        let labels = blocks.map { $0.spans.map(\.text).joined() }
        try require(labels.count == 9 && labels[1] == #"[package . "public.widgets"]"#
            && labels[2] == "description  \"\"\"…" && labels[3] == "ports  […"
            && labels[5] == "[[target]]" && labels[6] == "path  'notes#file'" && labels[7] == "[[target]]",
            "toml-structure-comments-multiline-values-and-array-tables")
        let pane = EditorDocumentPreviewPane(format: .toml, palette: EditorPreferences().palette)
        pane.present(.document(blocks), for: token)
        let position = (draft as NSString).range(of: "path = 'notes#file'").location
        try require(pane.reveal(sourceLine: 11, sourceOffset: position, generation: token)
            && pane.structure?.selectedSource?.offset == position, "toml-structure-exact-source-reveal")
        pane.structure?.setFilter("notes#file")
        try require(pane.structure?.matchCount == 1 && pane.structure?.numberOfRows == 2,
            "toml-structure-value-search-keeps-table-parent")
        let samples = [(draft, nil, ""),
            ("[valid]\r\n\"🧭\" = \t # More later\r\n", "=", "Enter a value after =."),
            ("feature = [{ enabled = true ]}\n", "]", "Unexpected closing bracket ]."),
            ("ports = [\n  [8080, 443],\n", "[", "This bracket needs a closing ].")]
        let editor = NativeTextEditorWindow(displayName: "Generated TOML", installChrome: { _ in })
        defer { editor.finishClose() }
        editor.selectLanguage(.toml)
        guard let content = editor.window?.contentView,
              let pill = UIVerification.viewTree(from: content).first(where: { $0.accessibilityIdentifier() == "editor-issues" }) as? NSButton else {
            throw Failure.check("native-toml-issue-button")
        }
        for (text, marker, message) in samples {
            let input = try TextDocumentValue.original(Data(text.utf8))
            editor.surface.install(input)
            let generation = editor.surface.generation
            let request = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: generation, text: input.text,
                format: input.format, language: .toml)
            guard case .presentation(let prepared) = await Task.detached(operation: {
                EditorPreparationOwner.prepare(request, .init())
            }).value else { throw Failure.check("toml-live-structure-check-did-not-prepare") }
            try require(editor.surface.present(prepared, for: generation), "toml-native-issue-presentation-rejected")
            let issue = prepared.outline.diagnostic
            if let marker {
                try require(prepared.diagnostics?.issues.count == 1 && prepared.diagnostics?.issues.first == issue
                    && issue?.offset == (input.text as NSString).range(of: marker).location && issue?.message == message,
                    "toml-live-structure-issue-range-and-message")
                try require(!pill.isHidden && pill.title == "TOML issue" && pill.toolTip?.contains(message) == true,
                            "toml-native-issue-format-and-tooltip")
            } else {
                try require(issue == nil && prepared.diagnostics?.issues.isEmpty != false && pill.isHidden, "toml-multiline-values-marked-as-issues")
            }
            try require(prepared.value.encoded == input.encoded, "toml-diagnostics-changed-the-draft")
        }
        return "TOML Structure reveals exact properties and checks missing values and unmatched delimiters without changing the draft."
    }

    static func incompleteJSONStructureCheck() throws -> String {
        let draft = "{ \"🧭\": true\n  \"later\": false }"
        let position = (draft as NSString).range(of: "\"later\"").location
        guard case .checked(let findings, false) = try LocalJSONCheck.checkGrammar(Array(draft.utf8), allowsComments: false),
              let finding = findings.first,
              case .document(let blocks)? = EditorDocumentPreview.prepare(draft, format: .json, cancelled: { false }) else {
            throw Failure.check("incomplete-json-structure-unavailable")
        }
        try require(blocks.count == 4 && blocks.compactMap(\.sourceOffset).contains(finding.offset)
            && blocks.contains { $0.sourceOffset == finding.offset && $0.spans.last?.text == finding.message }
            && blocks.contains { $0.sourceOffset == position && $0.spans.first?.text == "later" }
            && blocks.allSatisfy { $0.jsonRole == nil }, "incomplete-json-issue-and-recognizable-keys")
        let token = UUID(), pane = EditorDocumentPreviewPane(format: .json, palette: EditorPreferences().palette)
        pane.present(.document(blocks), for: token)
        pane.structure?.setFilter("later")
        try require(pane.structure?.matchCount == 1
            && pane.reveal(sourceLine: 2, sourceOffset: position, generation: token)
            && pane.structure?.selectedSource?.offset == position
            && pane.structure?.selectedJSONProperty == nil && pane.structure?.selectedJSONPointerOffset == nil,
            "incomplete-json-source-link-withholds-unverified-pointer-and-rename")
        let repaired = draft.replacingOccurrences(of: "true\n", with: "true,\n")
        guard case .document(let complete)? = EditorDocumentPreview.prepare(repaired, format: .json, cancelled: { false }) else {
            throw Failure.check("repaired-json-structure-unavailable")
        }
        try require(complete.count == 3 && complete.compactMap(\.sourceOffset).count == 3
            && complete.last?.jsonRole == .property, "repaired-json-did-not-restore-full-structure")
        return "Incomplete JSON Structure keeps the exact issue and recognized key links available until the draft is repaired."
    }

    static func xmlElementStructureCheck() async throws -> String {
        let text = """
            <?xml version="1.0"?>
            <!DOCTYPE Project SYSTEM "https://example.invalid/project.dtd">
            <Project xmlns="https://example.invalid/project">
              <PropertyGroup
                Condition="Debug > Release" Name="example">
                <!-- <CommentExample /> -->
                <Branch Name="🧭 &amp; literal"><![CDATA[<Example />]]></Branch>
                <Compile Include="Orbit.swift" />
              </PropertyGroup>
            </Project>
            """
        let bytes = Data(text.replacingOccurrences(of: "\n", with: "\r\n").utf8)
        let original = try TextDocumentValue.original(bytes)
        let generation = UUID()
        let request = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: generation,
            text: original.text, format: original.format, language: .xml,
            options: .init(documentPreview: .xml))
        guard case .presentation(let prepared) = await Task.detached(operation: {
            EditorPreparationOwner.prepare(request, .init())
        }).value, let preview = prepared.documentPreview, case .document(let rows) = preview.value else {
            throw Failure.check("xml-element-structure-unavailable")
        }
        try require(prepared.value.encoded == bytes && rows.map(\.kind) == [0, 1, 2, 2].map { .structure(depth: $0) }
            && rows.compactMap { $0.spans.first?.text } == ["Project", "PropertyGroup", "Branch", "Compile"]
            && rows[1].spans.last?.text.contains("Condition=\"Debug > Release\"") == true
            && rows[2].spans.last?.text.contains("🧭 &amp; literal") == true,
            "xml-element-structure-preserves-source-and-ignores-opaque-markup")
        let pane = EditorDocumentPreviewPane(format: .xml, palette: EditorPreferences().palette)
        pane.present(preview.value, for: generation)
        pane.structure?.setFilter("Orbit.swift")
        let offset = (original.text as NSString).range(of: "<Compile").location
        try require(pane.structure?.matchCount == 1
            && pane.reveal(sourceLine: 8, sourceOffset: offset, generation: generation)
            && pane.structure?.selectedSource?.offset == offset, "xml-element-structure-finds-attribute-and-source")
        guard case .document(let partial)? = EditorDocumentPreview.prepare("<Project><Branch></Project>",
            format: .xml, cancelled: { false }) else { throw Failure.check("xml-element-structure-partial") }
        try require(partial.map(\.kind) == [.structure(depth: 0), .structure(depth: 1), .paragraph]
            && partial.last?.spans.last?.text == "Expected </Branch> here.", "xml-element-structure-keeps-lexical-rows")
        return "XML Element Structure filters attributes, links to exact elements, and retains visible tags in an incomplete draft."
    }

    static func gitIgnoreRulesCheck() throws -> String {
        let rules = ["/Build/", "!Build/Keep.txt", ##"\#literal"##, #"\!literal"#, " #leading-space", #"name\ "#]
        let bytes = Data((["# Ignore rules", "", "    "] + rules).joined(separator: "\r\n").utf8)
        let input = try TextDocumentValue.original(bytes)
        let syntax = TextSyntax.color(input, language: .gitIgnore)
        guard case .tokens(let tokens) = syntax,
              case .document(let blocks)? = EditorDocumentPreview.prepare(input.text, format: .gitIgnore,
                syntax: syntax, cancelled: { false }) else { throw Failure.check("git-ignore-rules-unavailable") }
        try require(tokens.map(\.kind) == [.comment, .property, .keyword, .property, .property, .property, .property]
            && blocks.compactMap { $0.spans.first?.text } == rules
            && blocks[1].spans.last?.text == "  Negated pattern"
            && blocks[2...].allSatisfy { $0.spans.last?.text == "  Ignore pattern" }
            && input.encoded == bytes, "git-ignore-keeps-escaped-patterns-source-order-and-crlf")
        let pane = EditorDocumentPreviewPane(format: .gitIgnore, palette: EditorPreferences().palette)
        let generation = UUID()
        pane.present(.document(blocks), for: generation)
        pane.structure?.setFilter("Keep.txt")
        let offset = (input.text as NSString).range(of: rules[1]).location
        try require(pane.structure?.matchCount == 1
            && pane.reveal(sourceLine: 5, sourceOffset: offset, generation: generation)
            && pane.structure?.selectedSource?.offset == offset, "git-ignore-filters-and-reveals-the-selected-rule")
        return "Git Ignore Rules shows comments and pattern styles, preserves authored escapes, and filters and reveals exact rules."
    }

    static func iniStructureCheck() throws -> String {
        let draft = """
            root = true
            # This is a comment.
            [*.{swift,rs}]
            indent_style = space
            [core "🧭"]
            label: "A # literal"
            optional =
            [core "🧭"]
            indent_size = 4
            """
        guard case .document(let blocks)? = EditorDocumentPreview.prepare(draft, format: .ini, cancelled: { false }) else {
            throw Failure.check("ini-structure-unavailable")
        }
        try require(blocks.map { $0.spans.map(\.text).joined() } == ["root  true", "[*.{swift,rs}]", "indent_style  space",
            "[core \"🧭\"]", "label  \"A # literal\"", "optional  Empty value", "[core \"🧭\"]", "indent_size  4"],
            "ini-structure-global-values-quoted-contents-and-repeated-sections")
        let token = UUID(), pane = EditorDocumentPreviewPane(format: .ini, palette: EditorPreferences().palette)
        pane.present(.document(blocks), for: token)
        pane.structure?.setFilter("A # literal")
        try require(pane.structure?.matchCount == 1 && pane.structure?.numberOfRows == 2,
            "ini-structure-filter-keeps-the-correct-repeated-section")
        let offset = (draft as NSString).range(of: "label:").location
        try require(pane.reveal(sourceLine: 6, sourceOffset: offset, generation: token)
            && pane.structure?.selectedSource?.offset == offset, "ini-structure-exact-source-reveal")
        return "INI Structure groups sections in order and filters and reveals the exact value without resolving any other file."
    }

    static func styledPreviewCopyCheck() throws -> String {
        let formats: [(EditorDocumentPreview.Format, String)] = [
            (.markdown, "**Pacific 🧭** and [Reference](https://example.invalid/)"),
            (.html, "<p><strong>Pacific 🧭</strong> and <a href='https://example.invalid/'>Reference</a></p>")
        ]
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for (format, draft) in formats {
            let preview = EditorDocumentPreviewPane(format: format, palette: EditorPreferences().palette)
            preview.present(EditorDocumentPreview.prepare(draft, format: format, cancelled: { false }), for: UUID())
            let rendered = preview.reading.textView
            let text = "Pacific 🧭 and Reference"
            let range = (rendered.string as NSString).range(of: text)
            try require(range.location != NSNotFound && !preview.canCopyStyledText, "styled-preview-selection-required")
            rendered.setSelectedRange(range)
            guard preview.copyStyledText(to: board), board.string(forType: .string) == text,
                  let rtf = board.data(forType: .rtf), let decoded = NSAttributedString(rtf: rtf, documentAttributes: nil),
                  let font = decoded.attribute(.font, at: 0, effectiveRange: nil) as? NSFont else {
                throw Failure.check("styled-preview-clipboard-formats")
            }
            let reference = (decoded.string as NSString).range(of: "Reference")
            try require(decoded.string == text && NSFontManager.shared.traits(of: font).contains(.boldFontMask)
                && reference.location != NSNotFound && decoded.attribute(.link, at: reference.location, effectiveRange: nil) == nil
                && board.data(forType: .rtfd) == nil, "styled-preview-copy-keeps-style-and-inert-reference")
            let prior = board.changeCount
            preview.present(nil, for: UUID())
            try require(!preview.copyStyledText(to: board) && board.changeCount == prior,
                "stale-styled-preview-altered-the-clipboard")
        }
        return "Markdown and HTML previews copy only the current selection as styled text and plain text, including literal link labels. A stale preview leaves the clipboard alone."
    }

    static func markdownPreviewLineAnchorsCheck() throws -> String {
        let raw = ["# Trail", "", "A trail starts here 🧭", "**The trail bends** beside the lake.", "",
                   "~~~swift", "let first = 1", "", "let last = \"🌱\"", "~~~", "",
                   "> ~~~swift", "> let nested = 2", "> ~~~"].joined(separator: "\r\n")
        let value = try TextDocumentValue.original(Data(raw.utf8))
        let preview = EditorDocumentPreviewPane(format: .markdown, palette: EditorPreferences().palette)
        let generation = UUID()
        preview.present(EditorDocumentPreview.prepare(value.text, format: .markdown, cancelled: { false }), for: generation)
        var selectedLine: Int?
        preview.onSource = { position, revision in if revision == generation { selectedLine = position.line } }
        let rendered = preview.reading.textView
        for (line, marker) in [(4, "The trail bends"), (9, "let last"), (12, "│  let nested")] {
            let offset = (rendered.string as NSString).range(of: marker).location
            try require(offset != NSNotFound && preview.reveal(sourceLine: line, generation: generation)
                && rendered.selectedRange().location == offset, "markdown-preview-reveals-source-line-\(line)")
            selectedLine = nil
            preview.goToSelectedSource()
            try require(selectedLine == line, "markdown-preview-jumps-back-to-source-line-\(line)")
        }
        preview.present(nil, for: UUID())
        try require(!preview.reveal(sourceLine: 9, generation: generation) && value.encoded == Data(raw.utf8),
            "markdown-preview-line-links-retire-with-the-draft-generation")

        let longCode = "~~~swift\n" + (0..<80).map { "let row\($0) = \($0)\n" }.joined() + "~~~\n"
        let longGeneration = UUID()
        preview.frame.size = NSSize(width: 480, height: 240)
        preview.present(EditorDocumentPreview.prepare(longCode, format: .markdown, cancelled: { false }), for: longGeneration)
        preview.layoutSubtreeIfNeeded()
        let marker = (rendered.string as NSString).range(of: "let row40")
        let selection = NSRange(location: 0, length: 3)
        rendered.setSelectedRange(selection)
        preview.setFollowsSource(true)
        preview.follow(sourceLine: 42, generation: longGeneration)
        guard marker.location != NSNotFound, let layout = rendered.layoutManager, let container = rendered.textContainer else {
            throw Failure.check("markdown-preview-follow-visible-code-marker")
        }
        let glyphs = layout.glyphRange(forCharacterRange: marker, actualCharacterRange: nil)
        let top = layout.boundingRect(forGlyphRange: glyphs, in: container).minY + rendered.textContainerOrigin.y
        try require(abs(top - rendered.visibleRect.minY) < 12 && rendered.selectedRange() == selection,
            "markdown-preview-follows-the-visible-code-line-without-moving-the-selection")
        return "Markdown Preview links wrapped source prose and verified fence body lines and follows scrolling inside long code without replacing the selection."
    }

    static func markdownTableRowCheck() throws -> String {
        let rows = ["| Label 🧭 | Notes |", "| :--- | ---: |", "| First | an escaped \\| pipe |", "", "Text after the table"]
        let value = try TextDocumentValue.original(Data(rows.joined(separator: "\r\n").utf8))
        let text = value.text as NSString
        let window = NativeTextEditorWindow(displayName: "Generated Markdown Table", installChrome: { _ in })
        defer { window.finishClose() }
        window.selectLanguage(.markdown)
        let surface = window.surface
        surface.install(value)
        for (marker, preceding) in [("Label", 2), ("First", 3)] {
            let caret = NSRange(location: text.range(of: marker).location, length: 0)
            surface.textView.setSelectedRange(caret)
            guard case .replace(let edit) = EditorLineCommands.plan(.markdownTable(.insertRowBelow), text: value.text,
                selection: caret, maximumBytes: TextDocumentValue.maximumBytes) else { throw Failure.check("markdown-insert-table-row-plan") }
            var expected = rows
            expected.insert("| New value |  |", at: preceding)
            let candidate = try TextDocumentValue.edited(expected.joined(separator: "\n"), format: value.format)
            try require(surface.applyTextReplacement(edit, expecting: candidate, action: "Insert Table Row Below")
                && (surface.textView.string as NSString).substring(with: surface.textView.selectedRange()) == "New value"
                && candidate.encoded == Data(expected.joined(separator: "\r\n").utf8), "markdown-table-insertion-preserves-cells-and-encoding")
            surface.textView.undoManager?.undo()
            try require(surface.textView.string == value.text, "markdown-table-row-is-one-native-undo")
        }
        let quoted = rows.map { "> " + $0 }.joined(separator: "\n")
        let caret = NSRange(location: (quoted as NSString).range(of: "First").location, length: 0)
        guard case .refused(.noMarkdownTable(.insertRowBelow)) = EditorLineCommands.plan(.markdownTable(.insertRowBelow), text: quoted,
            selection: caret, maximumBytes: TextDocumentValue.maximumBytes) else { throw Failure.check("markdown-table-row-refuses-nested-table") }
        return "A Markdown table row can be inserted below a header or body row, with the first cell selected and original formatting preserved by native Undo."
    }

    static func markdownUnderlinedHeadingsCheck() async throws -> String {
        let raw = ["Trail 🧭 **setup**", "and settings", "  ======  ", "Start here.", "", "## Checks", "---",
                   "Keep the output.", "", "~~~text", "Inside fence", "----", "~~~", "", "> Quoted title", "> ----",
                   "", "More", "-", "Last."].joined(separator: "\r\n")
        let value = try TextDocumentValue.original(Data(raw.utf8))
        let request = EditorPreparationInput.presentation(.init(ticket: nil, generation: UUID(), text: value.text,
            format: value.format, language: .markdown, detectsLanguage: false, baseline: nil, options: .init(documentPreview: .markdown)))
        let result = await Task.detached { EditorPreparationOwner.prepare(request, .init()) }.value
        guard case .presentation(let prepared) = result, case .document(let blocks) = prepared.documentPreview?.value,
              let first = prepared.outline.scopes.first, let outlineFold = prepared.folds?.byLine[1],
              let contentStart = prepared.lines.start(ofLine: 4) else {
            throw Failure.check("markdown-underlined-heading-prepared")
        }
        try require(prepared.outline.entries.map(\.title) == ["Trail 🧭 setup and settings", "Checks", "More"]
            && prepared.outline.entries.map(\.depth) == [0, 1, 1]
            && prepared.outline.entries.map(\.line) == [1, 6, 18],
            "markdown-outline-mixes-heading-styles-without-fenced-quoted-or-rule-duplicates")
        try require(first.contentStartsAfterLine == 3 && outlineFold.hidden.location == contentStart - 1
            && (value.text as NSString).substring(with: outlineFold.opening) == " ",
            "markdown-fold-preserves-the-entire-underlined-heading")
        try require(blocks.first?.sourceLine == 1 && blocks.first?.lineAnchors.map(\.line) == [2],
            "markdown-multiline-heading-links-to-both-title-lines")
        let outlineOnly = EditorDocumentOutline.prepare(text: prepared.value.text, syntax: prepared.syntax, language: .markdown,
            lines: prepared.lines, cancelled: { false })
        try require(outlineOnly == prepared.outline && prepared.value.encoded == Data(raw.utf8),
            "markdown-outline-and-rendering-share-semantics-without-editing-the-draft")
        return "Markdown Outline recognizes underlined headings. Folding keeps the full title and underline visible, and the rendered title links back to each source line."
    }

    static func outlineCaretCheck(at generatedRoot: URL) async throws -> String {
        let text = "# Notes\n\n## Answer\nKeep this line visible.\n\n# Links\nLast section.\n"
        let value = try TextDocumentValue.original(Data(text.utf8))
        let owner = NativeTextEditorWindow(displayName: "Generated Outline Caret", supportsFileSidebar: true, installChrome: { _ in })
        defer { owner.finishClose() }
        owner.selectLanguage(.markdown)
        let settings = BrowserSettings(persist: false)
        settings.motion.mode = .off
        let visit = EditorSidebarVisit(shown: true, width: 224, folder: nil, mode: .outline)
        let files = EditorFileSidebar(document: generatedRoot.appendingPathComponent("Outline.md"), fileSystem: .init(),
            access: FolderAccessController(stateDirectory: nil), settings: settings, visit: visit, repository: nil,
            openChanges: Empty().eraseToAnyPublisher(), openFiles: { [] }, open: { _, _, _ in })
        owner.fileSidebar?.install(files, settings: settings, visit: visit)
        let surface = owner.surface
        surface.install(value)
        let request = EditorPreparationInput.presentation(.init(ticket: nil, generation: surface.generation,
            text: value.text, format: value.format, language: .markdown, detectsLanguage: false, baseline: nil, options: .init()))
        let prepared = await Task.detached { EditorPreparationOwner.prepare(request, .init()) }.value
        guard case .presentation(let draft) = prepared,
              surface.present(draft, for: surface.generation),
              let button = UIVerification.viewTree(from: files.view).compactMap({ $0 as? NSButton })
                .first(where: { $0.accessibilityIdentifier() == "editor-reveal-current-outline-item" }) else {
            throw Failure.check("outline-current-item-native-controls")
        }
        files.outline.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let caret = (text as NSString).range(of: "this line").location
        try require(surface.goToTextOffset(caret, generation: surface.generation)
            && files.outline.selectedRow == 0 && button.isEnabled, "outline-caret-mark-keeps-sidebar-selection")
        let current = files.outline.view(atColumn: 0, row: 1, makeIfNecessary: true)
        try require(current?.accessibilityLabel()?.contains("Current text position") == true,
            "outline-marks-the-enclosing-heading-accessibly")
        button.performClick(nil)
        try require(files.outline.selectedRow == 1 && surface.textView.selectedRange().location == caret,
            "outline-reveal-moves-the-sidebar-without-moving-the-caret")
        surface.textView.insertText("next ", replacementRange: .init(location: caret, length: 0))
        try require(surface.currentOutlineItem == nil && !button.isEnabled,
            "outline-reveal-refuses-a-stale-generation")
        return "The native Outline marks the caret’s scope without moving its selection. Reveal scrolls to that item without changing the text caret, and it waits for the current draft."
    }

    static func openEditorProblemsCheck() async throws -> String {
        let json = NativeTextEditorWindow(displayName: "Generated Rules.json", installChrome: { _ in })
        let xml = NativeTextEditorWindow(displayName: "Generated Outline.xml", installChrome: { _ in })
        defer { json.finishClose(); xml.finishClose() }
        let draft = try TextDocumentValue.original(Data("{\n  \"ready\": true\n  \"count\": 3\n}".utf8))
        json.selectLanguage(.json)
        json.surface.install(draft)
        let request = EditorPreparationInput.presentation(.init(ticket: nil, generation: json.surface.generation,
            text: draft.text, format: draft.format, language: .json, detectsLanguage: false, baseline: nil, options: .init()))
        let prepared = await Task.detached { EditorPreparationOwner.prepare(request, .init()) }.value
        guard case .presentation(let ready) = prepared, json.surface.present(ready, for: json.surface.generation),
              let jsonIssue = json.surface.currentReportedIssues?.issues.first else {
            throw Failure.check("problems-uses-the-current-native-check")
        }
        xml.selectLanguage(.xml)
        xml.surface.install(try TextDocumentValue.original(Data("<catalog>".utf8)))
        let xmlIssue = EditorDiagnostic(offset: 9, line: 1, column: 10, message: "Missing catalog closing tag")
        xml.surface.presentDiagnostics([xmlIssue], for: xml.surface.generation)
        let captured = EditorOpenSearch.captureReportedLocations(from: [json, xml], purpose: .problems)
        let (all, filter) = await Task.detached {
            (EditorOpenSearch.searchLocations(captured, query: "", omitted: 0, cancelled: { false }),
             EditorOpenSearch.searchLocations(captured, query: "catalog closing", omitted: 0, cancelled: { false }))
        }.value
        try require(all.matches.first?.range.location == jsonIssue.offset && all.matches.last?.range.location == xmlIssue.offset
            && filter.matches.count == 1 && filter.matches.first?.excerpt == xmlIssue.message,
            "problems-searches-open-reports-by-message-and-keeps-exact-offsets")
        guard let hit = filter.matches.first, EditorOpenSearch.matchIsCurrent(hit, in: xml) else {
            throw Failure.check("problems-current-report-can-navigate")
        }
        xml.surface.presentDiagnostics([], for: xml.surface.generation)
        try require(!EditorOpenSearch.matchIsCurrent(hit, in: xml), "problems-refuses-a-retired-issue-in-the-same-draft")
        guard let earlier = all.matches.first else { throw Failure.check("problems-generated-json-row") }
        json.surface.textView.insertText(" ", replacementRange: .init(location: 1, length: 0))
        try require(!EditorOpenSearch.matchIsCurrent(earlier, in: json), "problems-refuses-an-earlier-text-generation")
        return "Problems in Open Editors filters reported draft issues by text, retains their exact source offsets and refuses retired checks or changed drafts."
    }

    static func problemsSidebarCheck(at generatedRoot: URL) async throws -> String {
        let owner = NativeTextEditorWindow(displayName: "Generated Problems.json", supportsFileSidebar: true, installChrome: { _ in })
        defer { owner.finishClose() }
        let settings = BrowserSettings(persist: false)
        settings.motion.mode = .off
        let visit = EditorSidebarVisit(shown: true, width: 224, folder: nil, mode: .problems)
        var fileOpens = 0
        let files = EditorFileSidebar(document: generatedRoot.appendingPathComponent("Problems.json"), fileSystem: .init(),
            access: FolderAccessController(stateDirectory: nil), settings: settings, visit: visit, repository: nil,
            openChanges: Empty().eraseToAnyPublisher(), openFiles: { [] }, open: { _, _, _ in fileOpens += 1 })
        owner.fileSidebar?.install(files, settings: settings, visit: visit)
        guard let status = UIVerification.viewTree(from: files.view).first(where: {
            $0.accessibilityIdentifier() == "editor-sidebar-status"
        }) as? NSTextField, let input = files.searchField.delegate as? NativeQueryInput else {
            throw Failure.check("problems-sidebar-native-controls")
        }
        let surface = owner.surface
        func prepare(_ source: String, language: TextSyntaxLanguage) async throws {
            owner.selectLanguage(language)
            let draft = try TextDocumentValue.original(Data(source.utf8))
            surface.install(draft)
            let generation = surface.generation
            let request = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: generation, text: draft.text,
                format: draft.format, language: language)
            guard case .presentation(let result) = await Task.detached(operation: { EditorPreparationOwner.prepare(request, .init()) }).value,
                  surface.present(result, for: generation) else { throw Failure.check("problems-sidebar-preparation") }
        }
        func search(_ value: String) {
            files.searchField.stringValue = value
            input.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: files.searchField))
        }

        try await prepare("Unvalidated draft", language: .plain)
        try require(files.outline.numberOfRows == 0 && status.stringValue.hasPrefix("No current check"),
                    "problems-sidebar-unsupported-is-unchecked")
        try await prepare("{\n  \"ready\": true\n  \"count\": 3\n}", language: .json)
        guard let issue = surface.currentReportedIssues?.issues.first else { throw Failure.check("problems-sidebar-current-json-issue") }
        try require(files.outline.numberOfRows == 1 && files.searchField.accessibilityIdentifier() == "editor-problems-search"
            && files.outline.view(atColumn: 0, row: 0, makeIfNecessary: true)?.accessibilityLabel()?.contains(issue.message) == true,
                    "problems-sidebar-live-accessible-row")
        guard let offered = issue.repair(in: .json), let menu = files.menu(forRow: 0),
              let fix = menu.item(withTitle: "Insert Missing Comma"), fix.representedObject != nil,
              menu.item(withTitle: "Go to Issue") != nil else { throw Failure.check("problems-sidebar-fix-item") }
        let original = surface.textView.string
        let plan = EditorLineCommands.plan(offered.command, text: original,
            selection: .init(location: issue.offset, length: 0), maximumBytes: 4_096)
        guard case .replace(let edit) = plan else { throw Failure.check("problems-sidebar-fix-plan") }
        try require((original as NSString).replacingCharacters(in: edit.range, with: edit.text) == "{\n  \"ready\": true,\n  \"count\": 3\n}",
                    "problems-sidebar-fix-only-changes-punctuation")
        let other = EditorDiagnostic(offset: 1, line: 1, column: 2, message: "Generated additional issue")
        let earlier = surface.generation
        surface.presentDiagnostics([issue, other], hasMore: true, for: earlier)
        search("Generated additional")
        try require(files.outline.numberOfRows == 1 && status.stringValue.contains("additional issues"),
                    "problems-sidebar-filter-keeps-truncated-coverage")
        try require(files.menu(forRow: 0)?.items.map(\.title) == ["Go to Issue"], "problems-sidebar-no-unavailable-fix")
        files.selectMode(.outline)
        try require(files.searchField.stringValue.isEmpty && files.searchField.accessibilityIdentifier() == "editor-outline-search",
                    "problems-sidebar-outline-query-is-independent")
        files.selectMode(.problems)
        try require(files.searchField.stringValue == "Generated additional" && files.outline.numberOfRows == 1,
                    "problems-sidebar-filter-survives-mode-switch")
        files.outline.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        files.outline.onEnter?()
        try require(surface.textView.selectedRange().location == other.offset && fileOpens == 0,
                    "problems-sidebar-activates-exact-draft-location")
        search("")
        surface.textView.insertText(" ", replacementRange: .init(location: 0, length: 0))
        surface.presentDiagnostics([issue], for: earlier)
        try require(files.outline.numberOfRows == 0 && files.menu(forRow: 0) == nil && status.stringValue.hasPrefix("No current check"),
                    "problems-sidebar-retires-rows-on-edit")
        try await prepare("{\"ready\": true}", language: .json)
        try require(files.outline.numberOfRows == 0 && status.stringValue == "The current check reported no issues.",
                    "problems-sidebar-differentiates-a-clean-check")
        return "The native Problems sidebar filters and navigates current issues, offers the exact JSON repair when available, and retires the offer when the draft changes."
    }

    static func htmlTextBoundariesCheck() throws -> String {
        let fixtures = [
            ("SCRIPT", "const message = '<h1>Source sample</h1>';"),
            ("style", "footer::after { content: '<h1>Label</h1>'; }"),
            ("textarea", "<h1>Typed text</h1></textareax>"),
            ("script", "<!--<script>first</script><h1>Still script data</h1>-->")
        ]
        for (element, body) in fixtures {
            let text = "<\(element)>\(body)</\(element)><h1>Article 🧭</h1>"
            let source = text as NSString
            guard case .tokens(let tokens) = TextSyntax.color(text, language: .html, cancelled: { false }) else {
                throw Failure.check("html-script-and-text-element-tokenization")
            }
            try require(tokens.filter { $0.kind == .keyword }.map { source.substring(with: $0.range) }
                == [element, element, "h1", "h1"], "html-raw-text-does-not-mint-false-tags")
            try require(tokens.contains { $0.kind == .string && source.substring(with: $0.range) == body },
                        "html-raw-text-keeps-its-exact-source-range")
        }
        let text = fixtures[0].1
        let document = "<script>\(text)</script><h1>Article 🧭</h1>"
        guard let preview = EditorHTMLPreview.prepare(document, cancelled: { false }) else { throw Failure.check("html-preview-source") }
        let outline = EditorHTMLPreview.outline(from: preview, text: document, lines: .init(document),
            syntax: TextSyntax.color(document, language: .html, cancelled: { false }), cancelled: { false })
        try require(outline.entries.map(\.title) == ["Article 🧭"], "html-outline-keeps-the-real-heading-next-to-a-script")
        func newline(_ value: String, before marker: String, enabled: Bool = true) -> EditorIndentationPlan {
            let point = (value as NSString).range(of: marker).location
            return EditorIndentation.plan(.newline, text: value, selection: .init(location: point, length: 0),
                preferences: .fresh, maximumBytes: 4_096, language: .html, indentsCodeBlocks: enabled)
        }
        let pair = "  <Section aria-label='Generated 🧭'>  </section>"
        let caret = (pair as NSString).range(of: "  </section>").location
        try require(newline(pair, before: "  </section>") == .replace(.init(range: .init(location: caret, length: 2),
            text: "\n      \n  ", selection: .init(location: caret + 7, length: 0))), "html-return-between-confirmed-empty-block-tags")
        for value in ["<!--<div></div>-->", "<style><div></div></style>", "<div a=<div></div>", "<div/></div>", "<a></a>"] {
            let end = value.contains("</div>") ? "</div>" : "</a>"
            try require(newline(value, before: end) == .native, "html-return-keeps-ambiguous-raw-and-inline-text-native")
        }
        try require(newline("<div></div>", before: "</div>", enabled: false) == .native, "html-return-respects-block-opt-out")
        return "HTML highlighting keeps script, style and textarea text out of the tag outline. Return indents between supported empty block tags and keeps raw or inline text native."
    }

    static func makefileTargetsCheck() throws -> String {
        let raw = [
            "TOOLS :::= flags",
            #"# Comment with a continuation \"#,
            "commented: hidden",
            "all: prepare bundle",
            "\trecipe-only: hidden",
            "%.o: %.c",
            "override define GENERATED",
            "  define NESTED",
            "nested: hidden",
            "  endef",
            "template: hidden",
            "endef",
            #"MORE = value \"#,
            "continued: hidden",
            "compile bundle &: source.txt | output",
            ".RECIPEPREFIX := +",
            "+command: hidden",
            ".RECIPEPREFIX = # use the default",
            "clean::",
            "🧭/check: verify"
        ].joined(separator: "\r\n")
        let draft = try TextDocumentValue.original(Data(raw.utf8))
        let language = EditorOpeningSupport.syntax(forFilename: "Makefile")
        let (syntax, outline) = EditorBuildSyntax.prepare(draft.text, language: language, lines: .init(draft.text), cancelled: { false })
        try require(language == .makefile && outline.availability == .ready
            && outline.entries.map(\.title) == ["all", "%.o", "compile bundle", "clean", "🧭/check"]
            && outline.entries.map(\.line) == [4, 6, 15, 19, 20], "makefile-outline-ignores-assignments-recipes-and-definitions")
        guard let preview = EditorDocumentPreview.prepare(draft.text, format: .makefile,
            outline: outline, syntax: syntax, cancelled: { false }) else { throw Failure.check("makefile-target-preview") }
        let pane = EditorDocumentPreviewPane(format: .makefile, palette: EditorPreferences().palette)
        let generation = UUID()
        pane.present(preview, for: generation)
        pane.structure?.setFilter("source.txt")
        let offset = (draft.text as NSString).range(of: "compile bundle").location
        try require(pane.structure?.matchCount == 1 && pane.reveal(sourceLine: 15, sourceOffset: offset, generation: generation)
            && pane.structure?.selectedSource?.offset == offset && draft.encoded == Data(raw.utf8),
            "makefile-target-filter-and-source-navigation")
        let computed = "kept:\n.RECIPEPREFIX := $(PREFIX)\n:unknown-recipe\nunknown:"
        let (_, partial) = EditorBuildSyntax.prepare(computed, language: .makefile, lines: .init(computed), cancelled: { false })
        try require(partial.availability == .limited && partial.entries.map(\.title) == ["kept"],
            "computed-recipe-prefix-is-not-guessed")
        return "Makefile Targets filters rule headers and links to exact draft locations, excluding definitions, assignments and recipe lines."
    }

    static func javaPropertiesStructureCheck() throws -> String {
        let raw = [
            #"  ! comment ending with \"#,
            #"# another comment"#,
            #"sdk\:path = 🧭:/generated"#,
            #"names: blue, \"#,
            #"  #green"#,
            #"onlyKey"#,
            #"=empty key"#,
            #"more\ space : keep # literal"#,
            #"evenEscapes=blue\\"#,
            #"lastProperty = \u0041"#
        ].joined(separator: "\r\n")
        let original = try TextDocumentValue.original(Data(raw.utf8))
        let language = EditorOpeningSupport.syntax(forFilename: "gradle.properties")
        let syntax = TextSyntax.color(original, language: language)
        guard case .tokens(let tokens) = syntax, language == .javaProperties,
              EditorOpeningSupport.inlineSourceLanguage(forFilename: "messages.properties") == language else {
            throw Failure.check("java-properties-syntax-admission")
        }
        let source = original.text as NSString
        let outline = EditorDocumentOutline.prepare(text: original.text, syntax: syntax,
            language: language, lines: .init(original.text), cancelled: { false })
        try require(tokens.filter { $0.kind == .comment }.count == 2
            && outline.entries.map(\.title) == [#"sdk\:path"#, "names", "onlyKey", "Empty key", #"more\ space"#, "evenEscapes", "lastProperty"]
            && outline.entries.map(\.line) == [3, 4, 6, 7, 8, 9, 10],
            "java-properties-boundaries-continue-only-odd-escapes")
        guard let preview = EditorDocumentPreview.prepare(original.text, format: .javaProperties,
            outline: outline, syntax: syntax, cancelled: { false }) else { throw Failure.check("java-properties-preview") }
        let pane = EditorDocumentPreviewPane(format: .javaProperties, palette: EditorPreferences().palette)
        let generation = UUID()
        pane.present(preview, for: generation)
        pane.structure?.setFilter("keep # literal")
        let offset = source.range(of: #"more\ space"#).location
        try require(pane.structure?.matchCount == 1
            && pane.reveal(sourceLine: 8, sourceOffset: offset, generation: generation)
            && pane.structure?.selectedSource?.offset == offset
            && original.encoded == Data(raw.utf8), "java-properties-keeps-literal-values-and-exact-source")
        return "Java Properties shows authored keys and values, keeps escaped separators and continuations together, and filters to exact draft locations."
    }

    static func appleStringsStructureCheck() async throws -> String {
        let raw = [
            "/* A translator note */",
            #""Welcome 🧭" /* note */ = "A \"quote\" and \U00E9";"#,
            #""Cancel"; // Use the key as the value"#,
            #""Empty" = "";"#,
            "\"Multiline\" = \"Open",
            "folder\";"
        ].joined(separator: "\r\n")
        let draft = try TextDocumentValue.original(Data(raw.utf8))
        let language = EditorOpeningSupport.syntax(forFilename: "Localizable.strings")
        func outline(_ text: String) -> EditorDocumentOutline {
            EditorDocumentOutline.prepare(text: text, syntax: TextSyntax.color(text, language: language),
                language: language, lines: .init(text), cancelled: { false })
        }
        let table = outline(draft.text)
        try require(language == .appleStrings && EditorOpeningSupport.inlineSourceLanguage(forFilename: "Localizable.strings") == language
            && EditorOpeningSupport.recommendedTarget(for: "strings") == .systemDefault
            && table.availability == .ready && table.diagnostic == nil
            && table.entries.map(\.title) == ["Welcome 🧭", "Cancel", "Empty", "Multiline"]
            && table.entries.map(\.line) == [2, 3, 4, 5] && table.entries[1].valueRange == nil
            && table.entries[2].valueRange?.isEmpty == true, "apple-strings-quoted-keys-and-optional-values")
        guard let preview = EditorDocumentPreview.prepare(draft.text, format: .appleStrings, outline: table, cancelled: { false }),
              let firstValue = table.entries[0].valueRange else { throw Failure.check("apple-strings-preview") }
        let firstSource = (draft.text as NSString).substring(with: .init(location: firstValue.lowerBound, length: firstValue.count))
        let pane = EditorDocumentPreviewPane(format: .appleStrings, palette: EditorPreferences().palette)
        let generation = UUID()
        pane.present(preview, for: generation)
        pane.structure?.setFilter("Uses key as value")
        let offset = (draft.text as NSString).range(of: #""Cancel""#).location
        try require(firstSource == #"A \"quote\" and \U00E9"# && pane.structure?.matchCount == 1
            && pane.reveal(sourceLine: 3, sourceOffset: offset, generation: generation)
            && pane.structure?.selectedSource?.offset == offset && draft.encoded == Data(raw.utf8),
            "apple-strings-authored-values-filter-and-source-location")
        let missingTerminator = draft.text + "\n\"Pending\" = \"Value\""
        let partial = outline(missingTerminator)
        try require(partial.entries == table.entries && partial.availability == .limited
            && partial.diagnostic?.offset == (missingTerminator as NSString).length && partial.diagnostic?.line == 7
            && outline("\"Missing\" = ;").diagnostic?.message.contains("quoted value") == true
            && outline("\"Missing\" = \"Broken\\\"").diagnostic?.message.contains("Close this string") == true
            && outline("/*/").diagnostic?.message.contains("Close this comment") == true,
            "apple-strings-incomplete-draft-retains-earlier-entries-and-locates-issue")
        guard case .document(let rows) = EditorDocumentPreview.prepare(missingTerminator, format: .appleStrings,
                 outline: partial, cancelled: { false }), rows.last?.sourceLine == 7,
              rows.last?.sourceOffset == partial.diagnostic?.offset else { throw Failure.check("apple-strings-issue-link") }
        let editor = NativeTextEditorWindow(displayName: "Localizable.strings", installChrome: { _ in })
        defer { editor.finishClose() }
        editor.selectLanguage(.appleStrings)
        let incomplete = try TextDocumentValue.edited(missingTerminator, format: draft.format)
        editor.surface.install(incomplete)
        let current = editor.surface.generation
        let request = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: current, text: incomplete.text,
            format: incomplete.format, language: .appleStrings)
        guard case .presentation(let prepared) = await Task.detached(operation: {
            EditorPreparationOwner.prepare(request, .init())
        }).value, editor.surface.present(prepared, for: current), let content = editor.window?.contentView else {
            throw Failure.check("apple-strings-native-presentation")
        }
        let buttons = UIVerification.viewTree(from: content).compactMap { $0 as? NSButton }
        try require(prepared.diagnostics?.issues == partial.diagnostic.map { [$0] } && incomplete.encoded == prepared.value.encoded,
                    "apple-strings-live-diagnostics-preserve-encoding")
        try require(buttons.contains { $0.accessibilityIdentifier() == "editor-check-strings"
            && $0.toolTip == "Check Strings Structure" && !$0.isHiddenOrHasHiddenAncestor }, "apple-strings-native-check-button")
        try require(buttons.contains { $0.accessibilityIdentifier() == "editor-issues" && $0.title == "Apple Strings issue" && !$0.isHidden },
                    "apple-strings-native-issue-button")
        return "Apple Strings recognizes quoted keys, escapes and implicit values, and links the current draft or its first incomplete entry from Strings Table."
    }

    static func stringCatalogChoiceCheck() throws -> String {
        let draft = #"""
        {
          "sourceLanguage": "en", "version": "1.1",
          "strings": {
            "Open" : { "comment" : "Open the selected item", "localizations" : {
              "en" : { "stringUnit" : { "state" : "translated", "value" : "Open" } }
            } },
            "Close" : { "localizations" : { "fr" : { "stringUnit" : { "state" : "translated", "value" : "Fermer" } } } },
            "Settings" : { "localizations" : { "fr" : { "stringUnit" : { "state" : "needs_review", "value" : "Préférences" } } } },
            "Photos 🧭" : { "localizations" : { "fr" : { "variations" : { "device" : {
              "mac" : { "variations" : { "plural" : {
                "one" : { "stringUnit" : { "state" : "translated", "value" : "Une photo" } },
                "other" : { "stringUnit" : { "state" : "needs_review", "value" : "Des photos" } }
              } } }
            } } } } },
            "Count" : { "localizations" : {
              "en" : { "stringUnit" : { "value" : "%@ has %lld items" } },
              "fr" : { "stringUnit" : { "value" : "%2$lld éléments" } }
            } }
          }
        }
        """#
        guard case .rows(let source, let rows, let limited) = try LocalStringCatalogReview.read(draft),
              rows.count == 7 else { throw Failure.check("catalog-choice-source") }
        let choice = NativeTextEditorWindow.makeCatalogChoice(source: source, rows: rows, limited: limited)
        guard let content = choice.contentForVerification else { throw Failure.check("catalog-choice-content") }
        let views = UIVerification.viewTree(from: content)
        guard let field = views.compactMap({ $0 as? NSSearchField }).first,
              let table = views.compactMap({ $0 as? NSTableView }).first,
              let go = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Go to Source" }),
              let action = field.action else { throw Failure.check("catalog-choice-native-controls") }
        func search(_ text: String) -> Bool {
            field.stringValue = text
            return NSApp.sendAction(action, to: field.target, from: field)
        }
        try require(table.numberOfRows == 7 && field.maximumRecents == 0 && field.recentsAutosaveName == nil
            && search("fr review preferences") && table.numberOfRows == 1 && table.selectedRow == 0 && go.isEnabled,
            "catalog-choice-filters-native-locale-state-text")
        try require(search("") && table.numberOfRows == 7 && table.selectedRow == 2
            && rows[2].sourceOffset == (draft as NSString).range(of: #""fr" : { "stringUnit" : { "state" : "needs_review""#).location,
            "catalog-choice-keeps-exact-selected-source-after-clearing")
        try require(search("device mac plural other review") && table.numberOfRows == 1 && go.isEnabled
            && search("") && table.selectedRow == 4
            && rows[4].sourceOffset == (draft as NSString).range(of: #""other" : { "stringUnit""#).location,
            "catalog-choice-finds-a-translation-in-nested-device-and-plural-variants")
        try require(search("fr missing format arguments 1") && table.numberOfRows == 1 && go.isEnabled
            && search("") && table.numberOfRows == 7 && table.selectedRow == 6
            && rows[6].sourceOffset == (draft as NSString).range(of: #""fr" : { "stringUnit" : { "value" : "%2$lld"#).location,
            "catalog-choice-finds-a-format-argument-issue-at-the-exact-source")
        try require(search("no such planned key") && table.numberOfRows == 0 && !go.isEnabled,
                    "catalog-choice-empty-filter-retires-source-action")
        return "String Catalog review filters language, state, variant, format arguments and translated text and retains the exact JSON source selection."
    }

    static func markdownLinkChoiceCheck() throws -> String {
        let draft = [
            "# Opening",
            "",
            "🌱 [a **strong** label][guide] [one](#opening)[two](#opening)",
            "",
            "[guide]: ./docs/Guide.md",
            "",
            "![Preview](./assets/icon.png) and `[code](ignored.txt)`",
            "",
            "<https://example.invalid>",
            "",
            "```md", "[inside fence](ignored.txt)", "```"
        ].joined(separator: "\r\n")
        let source = draft as NSString
        guard case .links(let links, limited: false) = try EditorMarkdownPreview.reviewLinks(draft) else {
            throw Failure.check("markdown-links-review")
        }
        try require(links.map(\.target) == ["./docs/Guide.md", "#opening", "#opening", "./assets/icon.png", "https://example.invalid"]
            && links.map(\.line) == [3, 3, 3, 7, 9] && links.map(\.label).first == "a strong label"
            && links.map(\.isImage) == [false, false, false, true, false]
            && links.map(\.offset) == ["a **strong** label", "one]", "two]", "Preview]", "https://example.invalid"].map {
                source.range(of: $0).location
            }, "markdown-links-keep-utf16-positions-and-ignore-code")
        let repeated = String(repeating: "[bounded](./generated.md)\n\n", count: 257)
        guard case .links(let bounded, limited: true) = try EditorMarkdownPreview.reviewLinks(repeated), bounded.count == 256,
              case .unavailable = try EditorMarkdownPreview.reviewLinks(String(repeating: "x", count: (128 << 10) + 1)) else {
            throw Failure.check("markdown-links-bounded-review")
        }

        let choice = NativeTextEditorWindow.makeMarkdownLinksChoice(links, limited: false)
        guard let content = choice.contentForVerification else { throw Failure.check("markdown-links-choice-content") }
        let views = UIVerification.viewTree(from: content)
        guard let field = views.compactMap({ $0 as? NSSearchField }).first, let action = field.action,
              let table = views.compactMap({ $0 as? NSTableView }).first,
              let go = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Go to Source" }) else {
            throw Failure.check("markdown-links-native-controls")
        }
        field.stringValue = "image icon.png"
        try require(NSApp.sendAction(action, to: field.target, from: field) && table.numberOfRows == 1 && go.isEnabled,
                    "markdown-links-search-type-and-destination")
        field.stringValue = ""
        try require(NSApp.sendAction(action, to: field.target, from: field) && table.numberOfRows == 5 && table.selectedRow == 3,
                    "markdown-links-clear-keeps-the-exact-source-row")
        return "Markdown link review finds relative, same-page, reference and web links plus images by destination, with exact Unicode source positions and no linked-resource open."
    }

    static func schemaCompletionFilterCheck() throws -> String {
        let plain = (1...9).map { #""field\#($0)":{"type":"string"}"# }.joined(separator: ",")
        let schema = #"{"properties":{"port":{"type":"integer","default":8080,"description":"Listen port"},\#(plain)},"required":["port"]}"#
        let values = #"{"type":"integer","enum":[0,1,2,3,4,5,6,7,8,9]}"#
        for (draft, selection, proposal, query, actionTitle, defaults) in [
            ("{ }", NSRange(location: 2, length: 0), schema, "required listen", "Insert Property", true),
            ("null", NSRange(location: 0, length: 4), values, "7", "Insert Value", false)
        ] {
            guard case .suggestions(let plan) = try LocalJSONSchemaCompletion.suggest(in: draft,
                     selection: selection, allowsComments: false, schema: proposal), plan.candidates.count == 10 else {
                throw Failure.check("schema-completion-filter-fixture")
            }
            let choice = NativeTextEditorWindow.makeSchemaCompletionChoice(plan).sheet
            guard let content = choice.contentForVerification else { throw Failure.check("schema-completion-filter-content") }
            let views = UIVerification.viewTree(from: content)
            let buttons = views.compactMap { $0 as? NSButton }
            guard let filter = views.compactMap({ $0 as? NSSearchField }).first, let action = filter.action,
                  let table = views.compactMap({ $0 as? NSTableView }).first,
                  let insert = buttons.first(where: { $0.title == actionTitle }) else {
                throw Failure.check("schema-completion-filter-controls")
            }
            let checkbox = buttons.first { $0.title == "Use declared defaults" }
            try require(table.numberOfRows == 10 && (checkbox?.state == .on) == defaults,
                        "schema-completion-keeps-checkable-defaults")
            filter.stringValue = query
            try require(NSApp.sendAction(action, to: filter.target, from: filter) && table.numberOfRows == 1 && insert.isEnabled,
                        "schema-completion-filters-properties-and-values")
            filter.stringValue = "no suggested row"
            try require(NSApp.sendAction(action, to: filter.target, from: filter) && table.numberOfRows == 0 && !insert.isEnabled,
                        "schema-completion-empty-filter-withholds-insert")
        }
        return "Long JSON Schema lists filter native property and value suggestions, retain declared defaults, and withhold Insert when no row matches."
    }

    static func gitAttributesRulesCheck() throws -> String {
        let pattern = #""Generated 🧭/a \"quote\".txt""#
        let raw = [
            "  # comment",
            "[attr]source text diff",
            "  " + pattern + "\ttext eol=lf !diff",
            "*.png binary",
            "\"unfinished pattern",
            "Sources/** -text export-ignore"
        ].joined(separator: "\r\n")
        let input = try TextDocumentValue.original(Data(raw.utf8))
        let language = EditorOpeningSupport.syntax(forFilename: ".gitattributes")
        let syntax = TextSyntax.color(input, language: language)
        guard case .tokens(let tokens) = syntax, language == .gitAttributes,
              EditorOpeningSupport.inlineSourceLanguage(forFilename: ".gitattributes") == language else {
            throw Failure.check("git-attributes-syntax-admission")
        }
        let outline = EditorDocumentOutline.prepare(text: input.text, syntax: syntax,
            language: language, lines: .init(input.text), cancelled: { false })
        try require(tokens.map(\.kind) == [.comment, .keyword, .property, .string, .property,
            .type, .property, .string, .type, .property]
            && outline.entries.map(\.title) == ["[attr]source", pattern, "*.png", "\"unfinished pattern", "Sources/**"]
            && outline.entries.map(\.line) == [2, 3, 4, 5, 6], "git-attributes-quoted-patterns-macros-and-incomplete-input")
        guard let preview = EditorDocumentPreview.prepare(input.text, format: .gitAttributes, outline: outline,
            syntax: syntax, cancelled: { false }) else { throw Failure.check("git-attributes-structure") }
        let pane = EditorDocumentPreviewPane(format: .gitAttributes, palette: EditorPreferences().palette)
        let generation = UUID(), offset = (input.text as NSString).range(of: pattern).location
        pane.present(preview, for: generation)
        pane.structure?.setFilter("eol=lf")
        try require(pane.structure?.matchCount == 1 && pane.reveal(sourceLine: 3, sourceOffset: offset, generation: generation)
            && pane.structure?.selectedSource?.offset == offset && input.encoded == Data(raw.utf8), "git-attributes-filter-and-source")
        return "Git Attributes shows quoted patterns, macros and literal values in draft order, with exact Find and source navigation."
    }

    static func editorFontPreferencesCheck() throws -> String {
        let settings = BrowserSettings(persist: false)
        let native = NativeTextEditorWindow(displayName: "Generated editor font", installChrome: { _ in })
        defer { native.finishClose() }
        native.bindPreferences(to: settings)
        let surface = native.surface, text = surface.textView
        var preferences = settings.editorPreferences
        preferences.basePointSize = 14
        let draft = (1...180).map { "Generated line \($0)\t🧭\r\n" }.joined()
        surface.install(try .original(Data(draft.utf8)))
        native.window?.contentView?.layoutSubtreeIfNeeded()
        text.setSelectedRange(.init(location: 0, length: 0))
        text.insertText("Edit ", replacementRange: .init(location: 0, length: 0))
        let edited = text.string, generation = surface.generation
        let selected = NSRange(location: 2, length: 2)
        text.setSelectedRange(selected)
        try require(text.undoManager?.canUndo == true, "font-change-needs-an-existing-native-undo")
        for family in [EditorFontFamily.menlo, .monaco] {
            preferences.fontFamily = family
            settings.updateEditorPreferences(preferences)
            native.applyEditorPreferences(preferences, pointSize: 14)
            let requested = family.nativeFont(ofSize: 14)
            try require(text.font?.fontName == requested.fontName && text.font?.pointSize == 14
                && text.selectedRange() == selected, "editor-font-resolves-without-eating-selection")
        }
        settings.interfaceSize = .init(150)
        try require(text.font?.fontName == preferences.fontFamily.nativeFont(ofSize: 21).fontName
            && text.font?.pointSize == 21 && text.string == edited && surface.generation == generation
            && text.selectedRange() == selected && text.undoManager?.canUndo == true,
            "editor-font-survives-resize-with-bytes-selection-and-undo")
        text.undoManager?.undo()
        let restoredDraft = try TextDocumentValue.edited(text.string, format: surface.documentFormat)
        try require(restoredDraft.encoded == Data(draft.utf8), "editor-font-or-size-intercepted-native-undo")
        let snapshot = try settings.encodedSnapshot()
        let restored = BrowserSettings(persist: false, restoredData: snapshot)
        try require(restored.editorPreferences.fontFamily == .monaco && restored.interfaceSize.percent == 150
            && SettingsSearchCatalog.pages(matching: "Monaco").contains(.tools), "editor-font-preference-roundtrip-and-search")
        let legacy = try JSONDecoder().decode(EditorPreferences.self, from: Data("{}".utf8))
        try require(legacy.fontFamily == .system, "editor-font-legacy-system-monospace")
        let preview = EditorDocumentPreviewPane(format: .markdown, palette: .adaptive, fontFamily: .menlo)
        let value = EditorDocumentPreview.prepare("~~~swift\nlet generated = 1\n~~~", format: .markdown, cancelled: { false })
        preview.present(value, for: UUID())
        let rendered = preview.reading.textView
        func fontName() -> String? { (rendered.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.fontName }
        try require(fontName() == EditorFontFamily.menlo.nativeFont(ofSize: 12).fontName, "markdown-code-inherits-editor-monospace")
        let selection = NSRange(location: 4, length: 4)
        rendered.setSelectedRange(selection)
        preview.applySourceStyle(palette: .adaptive, fontFamily: .monaco)
        let archiveSource = TextPreviewView(accessibilityLabel: "Generated read-only preview", fontFamily: .monaco)
        try require(fontName() == EditorFontFamily.monaco.nativeFont(ofSize: 12).fontName
            && archiveSource.textView.font?.fontName == fontName() && rendered.selectedRange() == selection,
            "source-previews-share-the-editor-font-and-retain-the-selection")
        return "Editor and source preview fonts follow interface sizing, keep the current selection, preserve draft Undo, and show up in Settings search."
    }

    static func nameCompletionHandoffCheck() async throws -> String {
        let draft = "orbitVis\n// orbitVis\n"
        let value = try TextDocumentValue.original(Data(draft.utf8))
        let surface = NativeTextEditorSurface(frame: .zero)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 360), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = surface
        defer { window.close() }
        surface.setEditingLanguage(.swift)
        surface.install(value)
        let generation = surface.generation, text = surface.textView
        let request = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: generation,
            text: draft, format: value.format, language: .swift, options: .init())
        guard case .presentation(let prepared) = await Task.detached(operation: {
            EditorPreparationOwner.prepare(request, .init())
        }).value, surface.present(prepared, for: generation) else { throw Failure.check("name-completion-initial-outline") }
        text.setSelectedRange(.init(location: draft.utf16.count - 1, length: 0))
        try require(surface.nameCompletionInput() == nil, "name-completion-excludes-comment-text")
        text.setSelectedRange(.init(location: 8, length: 0))
        guard let input = surface.nameCompletionInput(), input.prefix == "orbitVis", surface.nameCompletion() == nil else {
            throw Failure.check("name-completion-can-start-without-current-file-declarations")
        }
        let peer = "func orbitVisible() {}\nfunc orbitVisitor() {}\nfunc otherName() {}\n"
        let outline = EditorDocumentOutline.prepare(text: peer, syntax: TextSyntax.color(peer, language: .swift),
            language: .swift, lines: .init(peer), cancelled: { false })
        let candidates = outline.completions(for: input.prefix, language: input.language, near: 0, allowsAbbreviations: false)
        try require(candidates.map(\.title) == ["orbitVisible", "orbitVisitor"], "open-outline-completion-requires-exact-prefix")
        try require(surface.applyNameCompletion("orbitVisible", using: input)
            && text.string == "orbitVisible\n// orbitVis\n", "open-outline-completion-only-replaces-the-captured-prefix")
        text.undoManager?.undo()
        try require(text.string == draft && !surface.applyNameCompletion("orbitVisitor", using: input),
            "name-completion-one-undo-rejects-old-capture")
        return "Name completion accepts an exact prefix in a draft without declarations, preserves its comment, and refuses a stale input after native Undo."
    }

    static func yamlBlockStructureCheck() async throws -> String {
        let draft = """
            ---
            jobs:
            - name: 🧭 First
              steps:
                - run: >-
                    hidden: scalar body
                - 'make # keep' # Drop this comment.
            - name: Second
              settings: [
                { hidden: flow body }
              ]
            defaults: &common
              color: blue
            link: *common
            ...
            ---
            "theme.color": 'night # blue'
            """
        let encoded = Data(draft.replacingOccurrences(of: "\n", with: "\r\n").utf8)
        let input = try TextDocumentValue.original(encoded)
        let generation = UUID()
        let request = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: generation, text: input.text,
            format: input.format, language: .yaml, options: .init(documentPreview: .yaml))
        guard case .presentation(let prepared) = await Task.detached(operation: {
            EditorPreparationOwner.prepare(request, .init())
        }).value, let preview = prepared.documentPreview,
              case .document(let blocks) = preview.value else { throw Failure.check("yaml-block-structure-unavailable") }
        let rows = blocks.map { $0.spans.map(\.text).joined() }
        try require(rows == ["Document 1", "jobs", "Item 1", "name  🧭 First", "steps", "Item 1", "run  >-",
            "Item 2  'make # keep'", "Item 2", "name  Second", "settings  [", "defaults  &common",
            "color  blue", "link  *common", "Document 2", #""theme.color"  'night # blue'"#],
            "yaml-block-structure-source-order-and-inert-values")
        let depths = blocks.compactMap { block in
            if case .structure(let depth) = block.kind { return depth }
            return nil
        }
        try require(depths == [0, 1, 2, 3, 3, 4, 5, 4, 2, 3, 3, 1, 2, 1, 0, 1]
            && prepared.value.encoded == encoded, "yaml-block-structure-indentless-sequences-and-unchanged-draft")
        let defaultsScope = prepared.outline.scopes.first { $0.entry.title == "defaults" }
        let sourceValue = input.text as NSString
        try require(defaultsScope?.end == sourceValue.range(of: "link: *common").location,
            "yaml-anchored-mapping-stays-foldable-without-taking-the-sibling")
        for (line, expected) in [("  defaults: &common", "\n    "), ("- &common", "\n  "), ("note: &common |3", "\n   ")] {
            let source = line as NSString
            let replacement = EditorYAMLSyntax.blockReturn(in: source, lineStart: 0, caret: source.length, width: 2)
            try require(replacement?.text == expected && replacement?.range == NSRange(location: source.length, length: 0),
                "yaml-anchored-block-return-keeps-its-indent-and-scalar-indicator")
        }
        let pane = EditorDocumentPreviewPane(format: .yaml, palette: EditorPreferences().palette)
        pane.present(preview.value, for: generation)
        pane.structure?.setFilter("Second")
        let offset = (input.text as NSString).range(of: "name: Second").location
        try require(pane.structure?.matchCount == 1 && pane.structure?.numberOfRows == 4
            && pane.reveal(sourceLine: 8, sourceOffset: offset, generation: generation)
            && pane.structure?.selectedSource?.offset == offset, "yaml-block-structure-exact-source-and-filtered-branch")
        guard case .document(let partial)? = EditorDocumentPreview.prepare("? complex\n: unsupported\nready: yes",
            format: .yaml, cancelled: { false }) else { throw Failure.check("yaml-block-structure-partial-unavailable") }
        try require(partial.count == 2 && partial.first?.sourceLine == 3 && partial.last?.sourceOffset == nil,
            "yaml-block-structure-declines-explicit-complex-keys")
        let referenceText = """
            defaults: &tone blue
            first: *tone
            other: { choice: &tone green, follow: *tone }
            caption: "&tone"
            # ignored: &tone
            note: &literal |-
              ignored: &tone
            last: *tone
            ...
            ---
            dangling: *tone
            """
        let referenceValue = try TextDocumentValue.original(Data(referenceText.utf8))
        let editor = NativeTextEditorWindow(displayName: "Generated YAML References", installChrome: { _ in })
        defer { editor.finishClose() }
        editor.selectLanguage(.yaml)
        let surface = editor.surface
        surface.install(referenceValue)
        let revision = surface.generation
        let referenceRequest = EditorPreparationInput.presentation(ticket: nil, surfaceGeneration: revision,
            text: referenceValue.text, format: referenceValue.format, language: .yaml)
        guard case .presentation(let references) = await Task.detached(operation: {
            EditorPreparationOwner.prepare(referenceRequest, .init())
        }).value, case .tokens(let tokens) = references.syntax,
              surface.present(references, for: revision) else { throw Failure.check("yaml-alias-preparation") }
        let source = referenceValue.text as NSString
        try require(references.outline.scopes.first { $0.entry.title == "note" }?.end == source.range(of: "last: *tone").location,
            "yaml-anchored-literal-fold-stays-inside-the-block-scalar")
        let aliases = tokens.filter { $0.kind == .yamlAlias }
        let anchors = tokens.filter { $0.kind == .yamlAnchor }
        try require(aliases.count == 4 && anchors.map { source.substring(with: $0.range) } == ["&tone", "&tone", "&literal"],
            "yaml-alias-recognition-keeps-quotes-comments-and-scalar-bodies-inert")
        let expectedAnchors: [NSRange?] = [anchors[0].range, anchors[1].range, anchors[1].range, nil]
        for (alias, expected) in zip(aliases, expectedAnchors) {
            surface.textView.setSelectedRange(.init(location: NSMaxRange(alias.range), length: 0))
            try require(surface.canFollowYAMLAlias && surface.selectedYAMLAnchor() == expected,
                "yaml-alias-matches-latest-anchor-only-in-the-current-document")
        }
        surface.install(referenceValue)
        surface.textView.setSelectedRange(aliases[0].range)
        try require(!surface.canFollowYAMLAlias && surface.selectedYAMLAnchor() == nil && surface.generation != revision,
            "yaml-alias-stale-preparation")
        return "YAML Block Structure groups nested and indentless items. Anchored blocks fold and indent, and aliases link to the nearest anchor in their own document."
    }

    static func sqlOutlineCheck(_ draft: String = generatedSQL, prepared: EditorDocumentOutline? = nil) throws -> String {
        let input = try TextDocumentValue.original(Data(draft.utf8))
        let source = input.text as NSString
        let syntax = TextSyntax.color(input, language: .sql)
        guard case .tokens(let tokens) = syntax else { throw Failure.check("SQL lexer refused the generated draft") }
        try require(tokens.contains { $0.kind == .string && source.substring(with: $0.range).hasPrefix("$body$") }
            && tokens.contains { $0.kind == .string && source.substring(with: $0.range).hasPrefix("E'It") },
            "SQL routine and escaped-string bodies stay opaque")
        let outline = prepared ?? EditorDocumentOutline.prepare(text: input.text, syntax: syntax,
            language: .sql, lines: .init(input.text), cancelled: { false })
        let names = [#""Lab"."Event🧭""#, #""Lab".current_event"#, #""Lab".recent_events"#, "events_lookup", #""Lab".status$kind"#]
        try require(outline.availability == .ready && outline.entries.map(\.title) == names
            && zip(outline.entries, names).allSatisfy { entry, name in entry.offset == source.range(of: name).location }
            && outline.entries.map(\.line) == [2, 3, 8, 9, 10] && outline.entries[1].kind == .function,
            "SQL outline jumped inside a body, comment or incomplete identifier")
        try require(input.encoded == Data(draft.utf8)
            && TextSyntax.color(input, language: .sql, cancelled: { true }) == .plain(.cancelled),
            "SQL preparation changed the draft or ignored cancellation")
        return "SQL outline finds table, view, index, type and routine names at their source offsets, ignoring quoted bodies and comments."
    }
    private static func languageDetectionChecks() throws -> String {
        for (source, expected) in [("{\"🧭\":true}", TextSyntaxLanguage.json), ("[1,2,3]", .json),
            ("// Build settings\n{\"name\":\"🧭\", \"ready\":true}", .jsonc),
            ("[\"https://example.invalid/path\", /* generated */ 1,]", .jsonc),
            ("[1,]", .jsonc),
            ("// Draft settings\n{name: 'Notes', count: +0x2a,}", .json5),
            ("['🧭',.5,Infinity]", .json5),
            ("#!/usr/bin/env -S python3 -u\nprint('ready')\n", .python),
            ("def hello(name: str) -> str:\n    return name\n", .python),
            ("#!/bin/zsh\necho ready\n", .shell), ("#!/usr/bin/env node\nconst ready = true;", .javascript),
            ("<?xml version=\"1.0\"?><root/>", .xml), ("<!DOCTYPE html><html></html>", .html),
            ("pub fn answer() -> u32 { 42 }", .rust), ("package main\n\nimport \"fmt\"\n", .go),
            ("export interface Item {\n    name: string;\n}\n", .typescript),
            ("func answer() -> Int { 42 }", .swift), ("CREATE TABLE files (name TEXT);", .sql),
            ("{\"ready\":true}\n{\"ready\":false}\n", .jsonLines),
            ("name,count\napples,3\noranges,4\n", .csv), ("name\tcount\napples\t3\noranges\t4\n", .tsv),
            ("---\nname: Traverse\ncount: 3\n", .yaml), ("[[source]]\nname = \"Archive\"", .toml),
            ("WEBVTT\n\n00:00.000 --> 00:00.300\nCue", .webVTT),
            ("\\documentclass{article}\n", .latex), ("syntax = \"proto3\";\n", .protobuf)] {
            try require(TextSyntaxLanguage.detected(in: source) == expected, "clear-editor-language-detection")
        }
        for source in ["Ordinary text", "{unfinished", "123", "#!/usr/bin/env unknown\n{}", "\n#!/bin/bash\necho ready",
                       "class Example:\n", "int answer = 42;", "first,second\nthis could,be prose\nso could,this"] {
            try require(TextSyntaxLanguage.detected(in: source) == nil, "ambiguous-editor-text-stays-plain")
        }
        try require(TextSyntaxLanguage.detected(in: "// Only a comment\n") == nil
            && TextSyntaxLanguage.detected(in: "/* incomplete */ {\"ready\":") == nil
            && TextSyntaxLanguage.detected(in: "/* valid scalar */ true") == nil
            && TextSyntaxLanguage.detected(in: "{\"url\":\"https://example.invalid/\"}") == .json
            && TextSyntaxLanguage.detected(in: "{record: () => 1}") == nil,
            "JSON detection keeps comment-like strings and refuses unfinished data and expressions")
        let suffix = TextSyntaxLanguage.python.suggestedFilenameExtension
        try require(FilenamePrompt.addingSuggestedExtension(suffix, to: "Script") == "Script.py"
            && FilenamePrompt.addingSuggestedExtension(TextSyntaxLanguage.rust.suggestedFilenameExtension, to: "Library") == "Library.rs"
            && FilenamePrompt.addingSuggestedExtension(TextSyntaxLanguage.yaml.suggestedFilenameExtension, to: "Config") == "Config.yaml"
            && FilenamePrompt.addingSuggestedExtension(TextSyntaxLanguage.jsonc.suggestedFilenameExtension, to: "Settings") == "Settings.jsonc"
            && FilenamePrompt.addingSuggestedExtension(TextSyntaxLanguage.json5.suggestedFilenameExtension, to: "Settings") == "Settings.json5"
            && FilenamePrompt.addingSuggestedExtension(suffix, to: "script.txt") == "script.txt"
            && FilenamePrompt.addingSuggestedExtension(TextSyntaxLanguage.plain.suggestedFilenameExtension, to: "Notes") == "Notes",
            "language-suggests-an-editable-new-filename-without-changing-an-explicit-extension")
        try require(TextSyntaxLanguage.detected(in: "{}", cancelled: { true }) == nil
            && TextSyntaxLanguage.detected(in: "{\"value\":\"" + String(repeating: "a", count: 32 * 1024) + "\"}") == nil,
            "language-detection-cancellation-and-byte-bound")
        var value = EditorPreferences()
        try require(value.canDetectLanguage(forFilename: "Untitled")
            && !value.canDetectLanguage(forFilename: "notes.txt")
            && !value.canDetectLanguage(forFilename: "Dockerfile"), "language-detection-filename-priority")
        value.defaultLanguage = .plain
        try require(!value.canDetectLanguage(forFilename: "Untitled"), "manual-default-language-wins")
        value.defaultLanguage = nil; value.detectsLanguageWithoutExtension = false
        try require(!value.canDetectLanguage(forFilename: "Untitled")
            && (try JSONDecoder().decode(EditorPreferences.self, from: JSONEncoder().encode(value))) == value,
            "language-detection-opt-out-roundtrip")
        return "Extensionless source, data, document and subtitle hints respect explicit names, manual defaults, opt-out and bounded input"
    }
    private static func lineCommentChecks() throws -> String {
        func apply(_ style: EditorLineCommentStyle, _ source: String, _ selection: NSRange) throws -> (String, NSRange) {
            guard case .replace(let edit) = EditorLineCommands.plan(.toggleLineComment(style), text: source,
                selection: selection, maximumBytes: TextDocumentValue.maximumBytes) else { throw Failure.check("comment-edit-plan") }
            return ((source as NSString).replacingCharacters(in: edit.range, with: edit.text), edit.selection)
        }
        let source = "  let compass = \"🧭\"\n\tlet value = 2\n\n"
        let marked = try apply(.slash, source, .init(location: 0, length: source.utf16.count))
        try require(marked.0 == "  // let compass = \"🧭\"\n\t// let value = 2\n\n", "comment-keeps-indentation-unicode-and-blank-lines")
        try require(try apply(.slash, marked.0, marked.1).0 == source, "comment-toggle-restores-exact-source")
        let mixed = "// first\nsecond\n"
        let nested = try apply(.slash, mixed, .init(location: 0, length: mixed.utf16.count))
        try require(nested.0 == "// // first\n// second\n"
            && (try apply(.slash, nested.0, nested.1).0) == mixed, "mixed-comments-toggle-one-layer")
        try require(try apply(.hash, "a\nb", .init(location: 0, length: 2)).0 == "# a\nb", "comment-next-line-start-excluded")
        let caret = try apply(.dash, "🧭", .init(location: 2, length: 0))
        try require(caret.0 == "-- 🧭" && caret.1 == .init(location: 5, length: 0), "comment-caret-utf16")
        try require(try apply(.slash, "", .init(location: 0, length: 0)).0 == "// ", "comment-empty-caret-ready-for-typing")
        try require(EditorLineCommands.plan(.toggleLineComment(.slash), text: "a", selection: .init(location: 0, length: 0), maximumBytes: 3) == .refused(.tooLarge), "comment-size-refuses-before-growth")
        try require(EditorLineCommands.plan(.toggleLineComment(.hash), text: "🧭", selection: .init(location: 1, length: 0), maximumBytes: 64) == .refused(.invalidSelection), "comment-refuses-surrogate-split")
        try require(TextSyntaxLanguage.json.lineCommentStyle == nil && TextSyntaxLanguage.xml.lineCommentStyle == nil
            && TextSyntaxLanguage.jsonc.lineCommentStyle == .slash
            && TextSyntaxLanguage.python.lineCommentStyle == .hash && TextSyntaxLanguage.sql.lineCommentStyle == .dash,
            "comment-language-policy")
        return "Language-aware comments preserve indentation, Unicode and native selection bounds; mixed/blank lines and byte refusal have focused regression coverage"
    }
    private static func newlineChecks() throws -> String {
        func plan(_ source: String, _ caret: Int, _ preferences: EditorIndentationPreferences = .fresh,
                  language: TextSyntaxLanguage = .json, maximumBytes: Int = 1024,
                  indentsJSONBlocks: Bool = true, indentsCodeBlocks: Bool = true) -> EditorIndentationPlan {
            EditorIndentation.plan(.newline, text: source, selection: .init(location: caret, length: 0),
                preferences: preferences, maximumBytes: maximumBytes, language: language,
                indentsJSONBlocks: indentsJSONBlocks, indentsCodeBlocks: indentsCodeBlocks)
        }
        func result(_ source: String, _ caret: Int, _ expected: String, _ expectedCaret: Int,
                    preferences: EditorIndentationPreferences = .fresh, language: TextSyntaxLanguage = .json,
                    indentsJSONBlocks: Bool = true) throws {
            guard case .replace(let edit) = plan(source, caret, preferences, language: language, indentsJSONBlocks: indentsJSONBlocks) else {
                throw Failure.check("smart-newline-replacement")
            }
            try require((source as NSString).replacingCharacters(in: edit.range, with: edit.text).utf16.elementsEqual(expected.utf16)
                && edit.selection == .init(location: expectedCaret, length: 0), "smart-newline-buffer-and-inner-caret")
        }
        try result("{}", 1, "{\n    \n}", 6)
        try result("  \"🧭\": [   ]", 9, "  \"🧭\": [\n      \n  ]", 16)
        try result("\t{}", 2, "\t{\n\t\t\n\t}", 5,
            preferences: .init(columns: 8, insertion: .tabs, continuesIndentation: true))
        try result("  {", 3, "  {\n      ", 10)
        try result("  text", 6, "  text\n  ", 9, language: .plain)
        try result(" \ttext", 6, " \ttext\n \t", 9, language: .swift)
        try require(plan("\"{}\"", 2) == .native, "json-string-delimiters-are-text")
        try require(plan("// {}", 4, language: .jsonc) == .native, "jsonc-line-comment-delimiters-are-text")
        try require(plan("/*\n{}", 4, language: .jsonc) == .native, "jsonc-multiline-comment-delimiters-are-text")
        let escaped = "{\"name\":\"quote \\\" {}\"}"
        try require(plan(escaped, (escaped as NSString).range(of: "{}").location + 1) == .native,
            "escaped-quote-does-not-end-JSON-string")
        try require(plan("{}", 1, language: .plain) == .native, "plain-mode-keeps-native-Return")
        var disabled = EditorIndentationPreferences.fresh; disabled.continuesIndentation = false
        try result("  {}", 3, "  {\n      \n  }", 10, preferences: disabled)
        try result("{}", 1, "{\n\t\n}", 3, preferences: .legacy)
        try require(plan("  {}", 3, disabled, indentsJSONBlocks: false) == .native,
            "explicit-JSON-opt-out-and-continuation-off-keep-native-Return")
        try require(plan("  text", 6, disabled, language: .plain) == .native,
            "new-JSON-default-preserves-existing-plain-continuation-opt-out")
        try result("  {}", 3, "  {\n  }", 6, indentsJSONBlocks: false)
        try require(plan("{}", 1, maximumBytes: 8) == .replace(.init(range: .init(location: 1, length: 0),
            text: "\n    \n", selection: .init(location: 6, length: 0))), "smart-Return-exact-byte-cap")
        try require(plan("{}", 1, maximumBytes: 7) == .refused(.tooLarge), "smart-Return-refuses-growth")
        try require(plan("{   }", 1, maximumBytes: 8) == .replace(.init(range: .init(location: 1, length: 3),
            text: "\n    \n", selection: .init(location: 6, length: 0))), "smart-Return-credits-replaced-whitespace")
        try require(plan("🧭{}", 1) == .refused(.invalidSelection), "smart-Return-refuses-surrogate-split")
        try require(EditorIndentation.plan(.newline, text: "{}", selection: .init(location: 1, length: 1),
            preferences: .fresh, maximumBytes: 1024, language: .json) == .native, "selected-Return-keeps-native-replacement")
        let distant = String(repeating: " ", count: 65_536) + "{}"
        guard case .replace(let continued) = plan(distant, 65_537, maximumBytes: 200_000) else {
            throw Failure.check("bounded-context-keeps-indentation-continuation")
        }
        try require(continued.text.utf16.count == 65_537, "bounded-context-does-not-guess-delimiters")

        let swift = "    if ready {"
        try result(swift + "    }", swift.utf16.count, swift + "\n        \n    }",
                   swift.utf16.count + 9, language: .swift)
        try require(plan(swift, swift.utf16.count, disabled, language: .swift, indentsCodeBlocks: false) == .native,
                    "swift-Return-opt-out")
        for source in ["// {", "/* /* nested */ {", "let raw = #\"not code {", "let pattern = /text{"] {
            try require(plan(source, source.utf16.count, language: .swift) == .native, "swift-Return-skips-comment-literal-or-ambiguous-slash")
        }
        for (language, source) in [(TextSyntaxLanguage.javascript, "const test = / {"), (.typescript, "const value = `literal {"),
                                   (.cpp, "auto raw = R\"test(literal {"), (.objectiveC, "NSString *value = @\"literal {"),
                                   (.css, ".card { background: url(data:generated{"), (.css, ".escaped\\{")] {
            try require(plan(source, source.utf16.count, language: language) == .native,
                "\(language.rawValue)-Return-keeps-literal-or-ambiguous-opening-native")
        }
        let type = "  const typed = (a: number) => {"
        try result(type + " }", type.utf16.count, type + "\n      \n  }", type.utf16.count + 7, language: .typescript)
        try require(plan(type, type.utf16.count, disabled, language: .typescript, indentsCodeBlocks: false) == .native,
            "typescript-Return-honors-shared-code-preference")
        let python = "    async def fetch(\n        name: str,\n    ) -> str:"
        try result(python, python.utf16.count, python + "\n        ", python.utf16.count + 9, language: .python)
        let pythonSuite = "  if ready:"
        try result(pythonSuite, pythonSuite.utf16.count, pythonSuite + "\n  \t", pythonSuite.utf16.count + 4,
                   preferences: .legacy, language: .python)
        for source in ["value:", "match:", "values[1:", "if values[1:", "if True: # comment:", "s = '''\nif ignored:"] {
            try require(plan(source, source.utf16.count, language: .python) == .native, "python-Return-skips-annotation-slice-comment-or-string")
        }
        return "Return expands JSON and supported code delimiters and indents Python suites, respecting lexical context, Unicode offsets, native selection and byte limits"
    }
    private static func bracketChecks() throws -> String {
        func plan(_ typed: String, _ prefix: String?, next: UInt16? = nil, owned: Bool = false,
                  language: TextSyntaxLanguage = .json, enabled: Bool = true) -> EditorBracketPairing.Plan {
            EditorBracketPairing.plan(typed, prefix: prefix, next: next, ownsNextClose: owned,
                language: language, enabled: enabled)
        }
        try require(plan("{", "") == .insert("{}", 125)
            && plan("[", "{\"🧭\": ", next: 125) == .insert("[]", 93), "JSON-opening-bracket-pairs")
        try require(plan("{", "/* closed */ ", language: .jsonc) == .insert("{}", 125), "JSONC-code-after-comment-pairs")
        try require(plan("{", "\"inside ") == .native && plan("[", "// ", language: .jsonc) == .native
            && plan("{", "/*\n ", language: .jsonc) == .native, "brackets-in-strings-and-comments-are-native")
        try require(plan("{", nil) == .native && plan("{", "", enabled: false) == .native
            && plan("{", "", language: .plain) == .native, "completion-bounds-language-and-opt-out")
        try require(plan("{", "", next: 34) == .native && plan("{}", "") == .native
            && plan("\"", "") == .native, "completion-does-not-wrap-content-paste-or-quotes")
        try require(plan("}", "{", next: 125, owned: true) == .skip
            && plan("]", "[", next: 93, owned: true) == .skip
            && plan("}", "{", next: 125) == .native
            && plan("}", "[", next: 93, owned: true) == .native
            && plan("}", "{\"", next: 125, owned: true) == .native,
            "closing-skip-requires-code-context-and-exact-inserted-provenance")
        try require(plan("(", "render", language: .swift) == .insert("()", 41)
            && plan("[", "render(", next: 41, language: .typescript) == .insert("[]", 93)
            && plan("{", "struct Generated ", language: .rust, enabled: false) == .native
            && plan("(", "", language: .json) == .native && plan(")", "render(", next: 41, language: .python) == .native,
            "code-bracket-pair-admission-and-language-boundaries")
        for (language, prefix) in [(TextSyntaxLanguage.swift, "let s = #\"literal "), (.python, "# comment "),
                                   (.javascript, "const r = /"), (.typescript, "const s = `literal "),
                                   (.rust, "let character = '"), (.cpp, "auto s = R\"gen(literal "),
                                   (.objectiveC, "NSString *s = @\"literal "), (.css, ".escaped\\")] {
            try require(plan("(", prefix, language: language) == .native,
                "\(language.rawValue)-completion-keeps-literal-comment-and-ambiguous-input-native")
        }
        try require(plan("(", String(repeating: " ", count: EditorIndentation.lexicalInputLimit), language: .swift) == .native,
            "code-pair-keeps-the-bounded-context-budget")
        return "JSON and optional code bracket proposals share native closing provenance, lexical context and finite lookbehind"
    }
    static func check() throws -> [String] {
        var named = EditorPreferences()
        for type in EditorOpeningSupport.fileTypes where !type.filenames.isEmpty {
            for name in type.filenames {
                try require(named.route(forFilename: name, command: .ordinaryOpen) == .traverse
                    && named.route(forFilename: name.uppercased(), command: .ordinaryOpen) == .traverse,
                    "named-text-types-use-the-shared-native-default")
            }
            try named.setTarget(.systemDefault, forExtension: type.fileExtension)
            try require(named.target(forFilename: type.sampleFilename) == .systemDefault,
                "named-type-explicit-system-choice-is-honored")
            try named.clearTarget(forExtension: type.fileExtension)
        }
        try require(named.target(forFilename: "Dockerfile.zip") == .systemDefault
            && named.target(forFilename: "README.pdf") == .systemDefault
            && named.target(forFilename: "folder/Dockerfile") == .systemDefault,
            "named-text-policy-does-not-use-prefixes-or-paths")
        let original = BrowserSettings(persist: false)
        var preferences = original.editorPreferences
        preferences.palette = .vivid; preferences.theme = .dark
        preferences.defaultLanguage = .jsonc; preferences.showsLineNumbers = false
        preferences.wrapsLines = false; preferences.basePointSize = 18
        preferences.windowArrangement = .separateWindows
        preferences.indentation = .init(columns: 8, insertion: .tabs, continuesIndentation: true)
        preferences.indentsJSONBlocks = false
        preferences.indentsCodeBlocks = false
        preferences.completesJSONBrackets = false
        preferences.completesJSONQuotes = true
        preferences.completesCodeBrackets = true
        preferences.showsMatchingBrackets = false
        preferences.includesGeneratedProjectFolders = true
        try preferences.setTarget(.traverse, forExtension: "json")
        original.updateEditorPreferences(preferences)
        original.showsGitFileBadges = true
        let encoded = try original.encodedSnapshot()
        let restored = BrowserSettings(persist: false, restoredData: encoded)
        try require(restored.editorPreferences == preferences, "actual-settings-preferences-roundtrip")
        try require(restored.showsGitFileBadges, "browser-git-badges-preference-roundtrip")
        var prior = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        var healthSnapshot = prior
        healthSnapshot["driveHealthLiveUpdates"] = true
        healthSnapshot.removeValue(forKey: "driveHealthPrivateBetaLiveOptIn")
        let olderHealth = BrowserSettings(persist: false, restoredData: try JSONSerialization.data(withJSONObject: healthSnapshot))
        try require(olderHealth.driveHealthLiveUpdates && !olderHealth.driveHealthPrivateBetaLiveOptIn,
                    "older-live-default-does-not-supply-beta-opt-in")
        healthSnapshot["driveHealthPrivateBetaLiveOptIn"] = true
        let optedInHealth = BrowserSettings(persist: false, restoredData: try JSONSerialization.data(withJSONObject: healthSnapshot))
        let healthRoundtrip = BrowserSettings(persist: false, restoredData: try optedInHealth.encodedSnapshot())
        try require(healthRoundtrip.driveHealthPrivateBetaLiveOptIn && healthRoundtrip.driveHealthLiveUpdates,
                    "explicit-beta-live-opt-in-roundtrips")
        healthRoundtrip.setDriveHealthLiveUpdates(false)
        try require(!healthRoundtrip.driveHealthLiveUpdatesSelected,
                    "turning-live-off-stops-the-effective-selection")
        guard var oldEditor = prior["editorPreferences"] as? [String: Any] else { throw Failure.check("encoded-editor-preferences-object") }
        oldEditor.removeValue(forKey: "indentation")
        oldEditor.removeValue(forKey: "indentsJSONBlocks")
        oldEditor.removeValue(forKey: "indentsCodeBlocks")
        oldEditor.removeValue(forKey: "completesJSONBrackets")
        oldEditor.removeValue(forKey: "completesJSONQuotes")
        oldEditor.removeValue(forKey: "completesCodeBrackets")
        oldEditor.removeValue(forKey: "showsMatchingBrackets")
        oldEditor.removeValue(forKey: "includesGeneratedProjectFolders")
        oldEditor.removeValue(forKey: "openingIndicator")
        oldEditor.removeValue(forKey: "findHighlightColor")
        oldEditor.removeValue(forKey: "windowArrangement")
        var legacySnapshot = prior; legacySnapshot["editorPreferences"] = oldEditor
        legacySnapshot.removeValue(forKey: "showsGitFileBadges")
        let legacy = BrowserSettings(persist: false, restoredData: try JSONSerialization.data(withJSONObject: legacySnapshot))
        var expectedLegacy = preferences; expectedLegacy.indentation = .legacy; expectedLegacy.windowArrangement = .tabs
        expectedLegacy.indentsJSONBlocks = true
        expectedLegacy.indentsCodeBlocks = true
        expectedLegacy.completesJSONBrackets = true
        expectedLegacy.completesJSONQuotes = false
        expectedLegacy.completesCodeBrackets = false
        expectedLegacy.showsMatchingBrackets = true
        expectedLegacy.includesGeneratedProjectFolders = false
        try require(legacy.editorPreferences == expectedLegacy && !legacy.showsGitFileBadges,
                    "older-settings-keep-their-editor-options-and-browser-badges-opt-in")
        var inheritedEditor = oldEditor
        inheritedEditor["indentation"] = ["columns": 4, "insertion": "tabs", "continuesIndentation": false] as [String: Any]
        var inheritedSnapshot = prior; inheritedSnapshot["editorPreferences"] = inheritedEditor
        let inherited = BrowserSettings(persist: false, restoredData: try JSONSerialization.data(withJSONObject: inheritedSnapshot))
        try require(inherited.editorPreferences.indentation == .legacy && inherited.editorPreferences.indentsJSONBlocks,
            "persisted-legacy-continuation-false-gets-independent-JSON-default")
        var explicitOptOut = inherited.editorPreferences; explicitOptOut.indentsJSONBlocks = false
        inherited.updateEditorPreferences(explicitOptOut)
        let optedOut = BrowserSettings(persist: false, restoredData: try inherited.encodedSnapshot())
        try require(optedOut.editorPreferences.indentation == .legacy && !optedOut.editorPreferences.indentsJSONBlocks,
            "explicit-new-JSON-opt-out-persists-with-old-continuation-choice")
        try require(EditorPreferences().indentation == .fresh, "fresh-indentation-defaults")
        prior["version"] = 19; prior.removeValue(forKey: "editorPreferences")
        let migrated = BrowserSettings(persist: false, restoredData: try JSONSerialization.data(withJSONObject: prior))
        try require(migrated.editorPreferences == .init() && migrated.preferencesPersistenceStatus.isEmpty,
                    "old-version-migrates-editor-defaults-without-losing-other-preferences")
        prior["version"] = BrowserSettings.preferencesVersion + 1
        let newer = BrowserSettings(persist: false, restoredData: try JSONSerialization.data(withJSONObject: prior))
        try require(!newer.preferencesPersistenceStatus.isEmpty, "future-preferences-preserved-session-only")
        var invalid = preferences; invalid.basePointSize = 200
        original.updateEditorPreferences(invalid)
        try require(original.editorPreferences == preferences, "invalid-live-preferences-refused")
        invalid = preferences; invalid.indentation.columns = EditorIndentationPreferences.supportedColumns.upperBound + 1
        original.updateEditorPreferences(invalid)
        try require(original.editorPreferences == preferences, "invalid-live-indentation-refused")
        for query in ["json", "SyNtAx", "editor theme", "default app", "line numbers", "external", "tab width", "spaces", "continue line indentation", "JSON blocks Return", "bracket completion", "find highlight", "native icon"] {
            try require(SettingsSearchCatalog.pages(matching: query).contains(.tools), "authored-search-tools-route")
        }
        try require(SettingsSearchCatalog.pages(matching: "saved names").contains(.privacy), "authored-search-privacy-route")
        try require(SettingsSearchCatalog.pages(matching: "json keyboard").isEmpty, "query-terms-match-one-category")
        try require(SettingsSearchCatalog.pages(matching: "  ") == BrowserSettingsView.Page.ordered, "empty-search-retains-category-order")
        try require(SettingsSearchCatalog.normalizedWords(String(repeating: "a", count: 400)).joined().count == 160,
                    "finite-search-prefix")
        return [try sourceHighlightChecks(), try sqlOutlineCheck(), try languageDetectionChecks(), try lineCommentChecks(), try newlineChecks(), try bracketChecks(), "Actual BrowserSettings roundtrip and version19 migration", "Older Live defaults do not supply private-beta opt-in; explicit choice roundtrips and turning Live off clears its effective selection", "Nested indentation roundtrip, legacy migration and invalid choices", "Future version and invalid live value refusal", "Actual finite authored catalog result routes"]
    }
}
#endif
