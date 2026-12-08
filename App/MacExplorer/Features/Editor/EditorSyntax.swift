import Foundation
#if canImport(FileOperations)
import FileOperations
#endif

struct EditorDiagnostic: Equatable, Sendable {
    let offset: Int
    let line: Int
    let column: Int
    let message: String
    let jsonRepair: LocalJSONCheck.PunctuationRepair?
    let xmlClosingTag: EditorMarkupSyntax.MissingClosingTag?
    let marksPreviousCharacter: Bool
    let firstProperty: LocalJSONCheck.SourceLocation?

    var missingDelimiter: LocalJSONCheck.Delimiter? {
        if case .insert(let delimiter) = jsonRepair?.kind { return delimiter }
        return nil
    }

    init(offset: Int, line: Int, column: Int, message: String, jsonRepair: LocalJSONCheck.PunctuationRepair? = nil,
         xmlClosingTag: EditorMarkupSyntax.MissingClosingTag? = nil, marksPreviousCharacter: Bool = false,
         firstProperty: LocalJSONCheck.SourceLocation? = nil) {
        self.offset = offset
        self.line = line
        self.column = column
        self.message = message
        self.jsonRepair = jsonRepair
        self.xmlClosingTag = xmlClosingTag
        self.firstProperty = firstProperty
        if case .insert = jsonRepair?.kind { self.marksPreviousCharacter = true }
        else { self.marksPreviousCharacter = marksPreviousCharacter }
    }

    init(_ issue: LocalJSONCheck.Issue) {
        self.init(offset: issue.offset, line: issue.line, column: issue.column,
                  message: issue.message, jsonRepair: issue.punctuationRepair, firstProperty: issue.firstProperty)
    }
}

struct EditorDiagnostics: Equatable, Sendable {
    var issues: [EditorDiagnostic] = []
    var hasMore = false
}

enum EditorDiagnosticCheck: Sendable {
    case checked(issues: [EditorDiagnostic], moreIssues: Bool)
    case unavailable(String)

    init(_ result: LocalJSONCheck.Result) {
        switch result {
        case .checked(let issues, let more): self = .checked(issues: issues.map(EditorDiagnostic.init), moreIssues: more)
        case .unavailable(let message): self = .unavailable(message)
        }
    }
}

enum TextSyntaxLanguage: String, Codable, Equatable, Sendable, CaseIterable {
    case plain, swift, python, json, jsonc, json5, jsonLines, javascript, typescript, rust, shell, sql, toml, css, scss, less, yaml, html, xml, markdown, dockerfile, makefile, ini
    case c, cpp, objectiveC, objectiveCPP, moduleMap, go, goModule, goWorkspace, kotlin, java, graphql, protobuf, hcl, csv, tsv, log, patch, cmake, xcconfig, xcodeProject, gitIgnore, gitAttributes, javaProperties, appleStrings
    case astro, vue, svelte, zig, zon, nix, editorConfig, ruby, perl, dart, lua, elixir, csharp, powershell, fsharp, haskell, ocaml, latex, bibtex
    case asciidoc, restructuredText, gettext, php, sshConfig, systemdUnit, desktopEntry, gitConfig, httpRequest, hurl, dotenv, nginx, r, julia, typst, fish, cue
    case subRip, webVTT, iCalendar, vCard
    case justfile, meson, kdl, gherkin, nushell, groovy, scala, clojure, edn, starlark, gdScript, ninja, windowsBatch, webAssembly, wgsl, tcl, systemVerilog, vhdl, pkl, fortran, prisma
    var title: String {
        switch self {
        case .plain: "Plain Text"
        case .swift: "Swift"
        case .python: "Python"
        case .gdScript: "GDScript"
        case .starlark: "Starlark"
        case .ruby: "Ruby"
        case .perl: "Perl"
        case .dart: "Dart"
        case .lua: "Lua"
        case .elixir: "Elixir"
        case .csharp: "C#"
        case .powershell: "PowerShell"
        case .fsharp: "F#"
        case .haskell: "Haskell"
        case .ocaml: "OCaml"
        case .latex: "LaTeX"
        case .bibtex: "BibTeX"
        case .asciidoc: "AsciiDoc"
        case .restructuredText: "reStructuredText"
        case .gettext: "Gettext Catalog"
        case .php: "PHP"
        case .sshConfig: "OpenSSH Configuration"
        case .systemdUnit: "systemd Unit"
        case .desktopEntry: "Desktop Entry"
        case .gitConfig: "Git Configuration"
        case .httpRequest: "HTTP Requests"
        case .hurl: "Hurl Requests"
        case .dotenv: "Environment File"
        case .nginx: "nginx Configuration"
        case .r: "R"
        case .julia: "Julia"
        case .typst: "Typst"
        case .json: "JSON"
        case .jsonc: "JSON with Comments"
        case .json5: "JSON5"
        case .jsonLines: "JSON Lines"
        case .javascript: "JavaScript"
        case .typescript: "TypeScript"
        case .rust: "Rust"
        case .shell: "Shell"
        case .windowsBatch: "Windows Batch"
        case .webAssembly: "WebAssembly Text"
        case .wgsl: "WebGPU Shading Language"
        case .tcl: "Tcl"
        case .systemVerilog: "SystemVerilog"
        case .vhdl: "VHDL"
        case .pkl: "Pkl"
        case .fortran: "Fortran (Free Form)"
        case .prisma: "Prisma"
        case .fish: "fish Shell"
        case .nushell: "Nushell"
        case .groovy: "Groovy"
        case .scala: "Scala"
        case .clojure: "Clojure"
        case .edn: "EDN"
        case .cue: "CUE"
        case .subRip: "SubRip"
        case .webVTT: "WebVTT"
        case .iCalendar: "iCalendar"
        case .vCard: "vCard"
        case .sql: "SQL"
        case .toml: "TOML"
        case .css: "CSS"
        case .scss: "SCSS"
        case .less: "Less"
        case .yaml: "YAML"
        case .html: "HTML"
        case .astro: "Astro"
        case .vue: "Vue"
        case .svelte: "Svelte"
        case .zig: "Zig"
        case .zon: "Zig Object Notation"
        case .nix: "Nix"
        case .xml: "XML"
        case .markdown: "Markdown"
        case .dockerfile: "Dockerfile"
        case .makefile: "Makefile"
        case .justfile: "Justfile"
        case .meson: "Meson"
        case .ninja: "Ninja"
        case .kdl: "KDL"
        case .gherkin: "Gherkin"
        case .cmake: "CMake"
        case .xcconfig: "Xcode Configuration"
        case .ini: "INI Configuration"
        case .editorConfig: "EditorConfig"
        case .c: "C"
        case .moduleMap: "Clang Module Map"
        case .cpp: "C++"
        case .objectiveC: "Objective-C"
        case .objectiveCPP: "Objective-C++"
        case .go: "Go"
        case .goModule: "Go Module"
        case .goWorkspace: "Go Workspace"
        case .kotlin: "Kotlin"
        case .java: "Java"
        case .graphql: "GraphQL"
        case .protobuf: "Protocol Buffers"
        case .hcl: "HCL"
        case .csv: "CSV"
        case .tsv: "TSV"
        case .log: "Text Log"
        case .patch: "Unified Diff"
        case .gitIgnore: "Git Ignore"
        case .gitAttributes: "Git Attributes"
        case .javaProperties: "Java Properties"
        case .appleStrings: "Apple Strings"
        case .xcodeProject: "Xcode Project (OpenStep)"
        }
    }
    static let systemdUnitSuffixes = ["automount", "device", "mount", "path", "scope", "service", "slice", "socket", "swap", "target", "timer"]

    static func inferred(extension value: String) -> Self {
        let suffix = value.lowercased()
        if systemdUnitSuffixes.contains(suffix) { return .systemdUnit }
        return switch suffix {
        case "swift", "swiftinterface": .swift
        case "py", "pyw", "pyi": .python
        case "gd": .gdScript
        case "bzl", "bazel", "star": .starlark
        case "rb", "rake", "rbi", "gemspec", "podspec": .ruby
        case "pl", "pm", "psgi": .perl
        case "dart": .dart
        case "lua": .lua
        case "ex", "exs": .elixir
        case "cs", "csx": .csharp
        case "ps1", "psm1", "psd1": .powershell
        case "fs", "fsi", "fsx": .fsharp
        case "hs": .haskell
        case "ml", "mli": .ocaml
        case "tex", "sty", "cls": .latex
        case "bib": .bibtex
        case "adoc", "asciidoc": .asciidoc
        case "rst": .restructuredText
        case "po", "pot": .gettext
        case "php", "phtml": .php
        case "sshconfig": .sshConfig
        case "desktop", "directory": .desktopEntry
        case "gitconfig": .gitConfig
        case "http", "rest": .httpRequest
        case "hurl": .hurl
        case "env": .dotenv
        case "nginxconf": .nginx
        case "r": .r
        case "jl": .julia
        case "typ": .typst
        case "json", "geojson", "webmanifest", "xcstrings", "ipynb", "slnf", "xctestplan": .json
        case "json5": .json5
        case "jsonc", "code-workspace", "code-snippets", "xcproj": .jsonc
        case "jsonl", "ndjson": .jsonLines
        case "js", "mjs", "cjs", "jsx": .javascript
        case "ts", "mts", "cts", "tsx": .typescript
        case "rs": .rust
        case "sh", "bash", "zsh": .shell
        case "bat", "cmd": .windowsBatch
        case "wat", "wast": .webAssembly
        case "wgsl": .wgsl
        case "tcl": .tcl
        case "v", "vh", "sv", "svh": .systemVerilog
        case "vhdl": .vhdl
        case "pkl": .pkl
        case "f90", "f95", "f03", "f08": .fortran
        case "prisma": .prisma
        case "fish": .fish
        case "nu": .nushell
        case "groovy", "gradle": .groovy
        case "scala", "sbt": .scala
        case "cue": .cue
        case "srt": .subRip
        case "vtt": .webVTT
        case "ics": .iCalendar
        case "vcard": .vCard
        case "sql": .sql
        case "toml": .toml
        case "css": .css
        case "scss": .scss
        case "less": .less
        case "yml", "yaml": .yaml
        case "htm", "html": .html
        case "astro": .astro
        case "vue": .vue
        case "svelte": .svelte
        case "zig": .zig
        case "zon": .zon
        case "nix": .nix
        case "clj", "cljs", "cljc": .clojure
        case "edn": .edn
        case "xml", "svg", "plist", "entitlements", "xib", "storyboard", "stringsdict", "xcprivacy", "xcscheme", "xhtml", "xcworkspacedata",
             "gpx", "kml", "rss", "atom", "csproj", "fsproj", "vbproj", "vcxproj", "props", "targets", "resx", "slnx": .xml
        case "md", "markdown", "mdown", "mkd", "rmd", "qmd": .markdown
        case "dockerfile", "containerfile": .dockerfile
        case "mk", "mak": .makefile
        case "just", "justfile": .justfile
        case "meson": .meson
        case "ninja": .ninja
        case "kdl": .kdl
        case "feature": .gherkin
        case "cmake": .cmake
        case "xcconfig": .xcconfig
        case "pbxproj": .xcodeProject
        case "ini": .ini
        case "editorconfig": .editorConfig
        case "properties": .javaProperties
        case "strings": .appleStrings
        case "c", "h": .c
        case "cc", "cpp", "cxx", "hh", "hpp", "hxx": .cpp
        case "m": .objectiveC
        case "modulemap": .moduleMap
        case "mm": .objectiveCPP
        case "go": .go
        case "gomodule": .goModule
        case "goworkspace": .goWorkspace
        case "kt", "kts": .kotlin
        case "java": .java
        case "graphql", "gql", "graphqls": .graphql
        case "proto": .protobuf
        case "hcl", "tf", "tfvars", "tofu": .hcl
        case "csv": .csv
        case "tsv": .tsv
        case "log": .log
        case "diff", "patch": .patch
        default: .plain
        }
    }
    static func shebangCommand(_ firstLine: String) -> String? {
        guard firstLine.hasPrefix("#!") else { return nil }
        let words = firstLine.dropFirst(2).split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard let executable = words.first else { return nil }
        let command = (String(executable) as NSString).lastPathComponent
        guard command == "env" else { return command }
        var arguments = words.dropFirst()
        if arguments.first == "-S" { arguments = arguments.dropFirst() }
        guard let interpreter = arguments.first, !interpreter.hasPrefix("-") else { return nil }
        return (String(interpreter) as NSString).lastPathComponent
    }

    var lineCommentStyle: EditorLineCommentStyle? {
        switch self {
        case .swift, .jsonc, .json5, .javascript, .typescript, .rust, .c, .cpp, .objectiveC, .objectiveCPP, .moduleMap, .go, .goModule, .goWorkspace, .kotlin, .java, .groovy, .scala,
             .protobuf, .scss, .less, .xcconfig, .xcodeProject, .appleStrings, .zig, .zon, .dart, .csharp, .fsharp, .typst, .cue, .kdl, .wgsl, .systemVerilog, .pkl, .prisma: .slash
        case .python, .gdScript, .starlark, .ruby, .perl, .shell, .fish, .nushell, .toml, .yaml, .dockerfile, .makefile, .cmake, .meson, .graphql, .hcl, .nix, .editorConfig, .elixir, .powershell, .sshConfig, .hurl: .hash
        case .sql, .lua, .vhdl: .dash
        case .fortran: .bang
        case .haskell: .haskell
        case .ini, .clojure, .edn: .semicolon
        case .webAssembly: .doubleSemicolon
        case .systemdUnit, .desktopEntry, .gitConfig, .dotenv, .nginx, .r, .julia, .gherkin, .ninja: .hash
        case .tcl: nil // A hash only starts a comment where a new command can begin.
        case .html, .xml, .astro, .vue, .svelte: .html
        case .css: .cssBlock
        // Do not insert invalid line comments into strict JSON or plain prose.
        case .plain, .json, .jsonLines, .markdown, .httpRequest, .justfile, .windowsBatch,
             .csv, .tsv, .log, .patch, .gitIgnore, .gitAttributes, .javaProperties, .ocaml, .latex, .bibtex, .asciidoc, .restructuredText, .gettext,
             .php, .subRip, .webVTT, .iCalendar, .vCard: nil
        }
    }

    var isJSON: Bool { self == .json || self == .jsonc || self == .jsonLines }
    var isStylesheet: Bool { self == .css || self == .scss || self == .less }
    var isProseMarkup: Bool { self == .asciidoc || self == .restructuredText }
}
struct TextSyntaxToken: Equatable, Sendable {
    enum Kind: CaseIterable, Hashable, Sendable {
        case keyword, property, string, number, literal, punctuation, type, function, comment, logWarning, logError
        case patchFile, patchHunk, patchAddition, patchDeletion
        case yamlAnchor, yamlAlias
    }
    let range: NSRange
    let kind: Kind
}
enum TextSyntaxResult: Equatable, Sendable {
    enum Fallback: Error, Equatable, Sendable {
        case tokenBudget, commentNesting, stringNesting, escapedJavaStructure, ambiguousScalaStructure, ambiguousPerlStructure, incompleteSQL, cancelled
    }
    case tokens([TextSyntaxToken])
    case plain(Fallback)
}

// Presentation only. The loop consumes UTF-16 code units, so its ranges can be
// applied directly to NSTextStorage without byte/grapheme index conversions.
// It never executes/validates source or mutates text/Undo/document state.
enum TextSyntax {
    static let maximumTokens = 65_536
    static let maximumCommentNesting = 32
    static func color(_ value: TextDocumentValue, language: TextSyntaxLanguage,
                      cancelled: @Sendable () -> Bool = { false }) -> TextSyntaxResult {
        color(value.text, language: language, cancelled: cancelled)
    }

    static func color(_ text: String, language: TextSyntaxLanguage,
                      cancelled: @Sendable () -> Bool = { false }) -> TextSyntaxResult {
        scan(text, language: language, stylesWords: true, cancelled: cancelled)
    }

    /// Smart typing needs opaque ranges and, for some languages, punctuation.
    /// Use the same lexical boundaries without classifying identifiers.
    static func contextTokens(_ text: String, language: TextSyntaxLanguage,
                              cancelled: @Sendable () -> Bool = { false }) -> TextSyntaxResult {
        scan(text, language: language, stylesWords: false, cancelled: cancelled)
    }

    static func closedSQLTokens(_ text: String, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        scan(text, language: .sql, stylesWords: true, needsClosedSQL: true, cancelled: cancelled)
    }

    private static func scan(_ text: String, language: TextSyntaxLanguage, stylesWords: Bool, needsClosedSQL: Bool = false,
                             cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        if cancelled() { return .plain(.cancelled) }
        if language == .plain || language == .csv || language == .tsv { return .tokens([]) }
        if language.isProseMarkup {
            return EditorProseMarkupSyntax.prepare(text, language: language, lines: .init(text), cancelled: cancelled).0
        }
        if language == .gettext { return EditorGettextSyntax.prepare(text, lines: .init(text), cancelled: cancelled).0 }
        if language == .sshConfig { return EditorSSHConfigSyntax.prepare(text, lines: .init(text), cancelled: cancelled).0 }
        if language == .gitConfig { return EditorGitConfigSyntax.prepare(text, lines: .init(text), cancelled: cancelled).0 }
        if language == .httpRequest || language == .hurl {
            return EditorHTTPRequestSyntax.prepare(text, lines: .init(text), hurl: language == .hurl, cancelled: cancelled).0
        }
        if language == .dotenv { return EditorDotEnvSyntax.prepare(text, lines: .init(text), cancelled: cancelled).0 }
        if language == .nginx { return EditorNginxSyntax.prepare(text, lines: .init(text), cancelled: cancelled).0 }
        if language == .typst { return EditorTypstSyntax.prepare(text, lines: .init(text), cancelled: cancelled).0 }
        if language == .fish { return EditorFishSyntax.prepare(text, lines: .init(text), cancelled: cancelled).0 }
        if language == .nushell { return EditorNushellSyntax.color(text, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .groovy { return EditorGroovySyntax.color(text, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .scala { return EditorScalaSyntax.color(text, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .cue { return EditorCUESyntax.prepare(text, lines: .init(text), cancelled: cancelled).0 }
        if language == .justfile { return EditorJustfileSyntax.prepare(text, lines: .init(text), cancelled: cancelled).0 }
        if let format = EditorGoManifestSyntax.Format(language) {
            return EditorGoManifestSyntax.prepare(text, format: format, lines: .init(text), cancelled: cancelled).0
        }
        if language == .kdl { return EditorKDLSyntax.prepare(text, stylesWords: stylesWords, cancelled: cancelled).0 }
        if language == .gherkin { return EditorGherkinSyntax.prepare(text, lines: .init(text), cancelled: cancelled).0 }
        if let format = EditorContentLineSyntax.Format(language) {
            return stylesWords ? EditorContentLineSyntax.prepare(text, format: format, lines: .init(text), cancelled: cancelled).0 : .tokens([])
        }
        if let format = EditorSubtitleSyntax.Format(language) {
            return stylesWords ? EditorSubtitleSyntax.prepare(text, format: format, lines: .init(text), cancelled: cancelled).0 : .tokens([])
        }
        let units = Array(text.utf16)
        if language == .log { return stylesWords ? EditorLogSyntax.color(units, cancelled: cancelled) : .tokens([]) }
        if language == .patch { return stylesWords ? EditorPatchSyntax.color(units, cancelled: cancelled) : .tokens([]) }
        if language == .gitIgnore { return stylesWords ? EditorGitIgnoreSyntax.color(units, cancelled: cancelled) : .tokens([]) }
        if language == .gitAttributes { return stylesWords ? EditorGitAttributesSyntax.color(units, cancelled: cancelled) : .tokens([]) }
        if language == .javaProperties { return EditorJavaPropertiesSyntax.color(units, cancelled: cancelled) }
        if language == .appleStrings { return EditorAppleStringsSyntax.color(units, cancelled: cancelled) }
        if language == .xcodeProject { return EditorXcodeProjectSyntax.color(units, cancelled: cancelled) }
        if language == .java, let fallback = EditorJavaLexical.structuralFallback(units, cancelled: cancelled) { return .plain(fallback) }
        if language.isJSON || language == .json5 {
            return colorJSON(units, records: language == .jsonLines, json5: language == .json5, cancelled: cancelled)
        }
        if language.isStylesheet { return EditorCSSSyntax.color(units, language: language, cancelled: cancelled) }
        if language == .yaml { return EditorYAMLSyntax.color(units, cancelled: cancelled) }
        if language == .ini || language == .editorConfig || language == .systemdUnit || language == .desktopEntry {
            let style: EditorINISyntax.Style = switch language {
            case .editorConfig: .editorConfig
            case .systemdUnit: .systemd
            case .desktopEntry: .desktopEntry
            default: .ini
            }
            return EditorINISyntax.color(units, style: style, cancelled: cancelled)
        }
        if language == .graphql { return EditorGraphQLSyntax.color(units, cancelled: cancelled) }
        if language == .hcl { return EditorHCLSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .nix {
            return withoutActuallyEscaping(cancelled) { EditorNixSyntax.color(units, stylesWords: stylesWords, cancelled: $0) }
        }
        if language == .clojure || language == .edn {
            return EditorClojureSyntax.color(units, language: language, stylesWords: stylesWords, cancelled: cancelled)
        }
        if language == .ruby {
            return withoutActuallyEscaping(cancelled) { EditorRubySyntax.color(units, stylesWords: stylesWords, cancelled: $0) }
        }
        if language == .perl {
            return withoutActuallyEscaping(cancelled) { EditorPerlSyntax.color(units, stylesWords: stylesWords, cancelled: $0) }
        }
        if language == .lua {
            return withoutActuallyEscaping(cancelled) { EditorLuaSyntax.color(units, stylesWords: stylesWords, cancelled: $0) }
        }
        if language == .elixir {
            return withoutActuallyEscaping(cancelled) { EditorElixirSyntax.color(units, stylesWords: stylesWords, cancelled: $0) }
        }
        if language == .csharp {
            return EditorCSharpSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled)
        }
        if language == .powershell {
            return EditorPowerShellSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled)
        }
        if language == .fsharp {
            return EditorFSharpSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled)
        }
        if language == .haskell {
            return EditorHaskellSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled)
        }
        if language == .ocaml {
            return EditorOCamlSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled)
        }
        if language == .php { return EditorPHPSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .r { return EditorRSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .julia { return EditorJuliaSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .latex {
            return withoutActuallyEscaping(cancelled) { EditorLaTeXSyntax.color(units, stylesWords: stylesWords, cancelled: $0) }
        }
        if language == .bibtex {
            return withoutActuallyEscaping(cancelled) { EditorBibTeXSyntax.color(units, stylesWords: stylesWords, cancelled: $0) }
        }
        if language == .zig || language == .zon {
            return withoutActuallyEscaping(cancelled) { cancellation in
                EditorZigSyntax.color(units, language: language, stylesWords: stylesWords, cancelled: cancellation)
            }
        }
        if language == .html || language == .xml {
            return EditorMarkupSyntax.color(units, xml: language == .xml, cancelled: cancelled)
        }
        if language == .vue || language == .svelte || language == .astro {
            return EditorComponentSyntax.color(units, language: language, stylesWords: stylesWords, cancelled: cancelled)
        }
        if language == .markdown { return EditorMarkdownSyntax.color(units, cancelled: cancelled) }
        if [.c, .cpp, .objectiveC, .objectiveCPP, .moduleMap].contains(language) {
            return EditorCFamilySyntax.color(units, language: language, cancelled: cancelled)
        }
        if language == .dockerfile || language == .makefile {
            return EditorBuildSyntax.color(units, language: language, cancelled: cancelled)
        }
        if language == .cmake { return EditorCMakeSyntax.color(units, cancelled: cancelled) }
        if language == .meson { return EditorMesonSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .ninja { return EditorNinjaSyntax.color(units, cancelled: cancelled) }
        if language == .windowsBatch { return EditorWindowsBatchSyntax.color(units, cancelled: cancelled) }
        if language == .webAssembly { return EditorWebAssemblySyntax.color(units, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .wgsl { return EditorWGSLSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .tcl { return EditorTclSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .systemVerilog { return EditorSystemVerilogSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .vhdl { return EditorVHDLSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .pkl { return EditorPklSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .fortran { return EditorFortranSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .prisma { return EditorPrismaSyntax.color(units, stylesWords: stylesWords, cancelled: cancelled) }
        if language == .xcconfig { return EditorXcodeConfigurationSyntax.color(units, cancelled: cancelled) }
        var tokens: [TextSyntaxToken] = []
        tokens.reserveCapacity(min(stylesWords ? 2048 : 256, units.count / 4))
        var index = 0, consumed = 0
        func letter(_ unit: UInt16) -> Bool {
            EditorLexicalCursor.asciiIdentifierStart(unit) || unit >= 128 && language != .dart
                || unit == 36 && (language == .java || language == .dart)
        }
        func digit(_ unit: UInt16) -> Bool { (48...57).contains(unit) }
        func at(_ offset: Int, _ unit: UInt16) -> Bool { offset < units.count && units[offset] == unit }
        func advance(_ count: Int = 1) -> Bool {
            index += count; consumed += count
            if consumed >= 256 { consumed = 0; return !cancelled() }
            return true
        }
        func append(_ start: Int, _ kind: TextSyntaxToken.Kind) -> Bool {
            guard tokens.count < maximumTokens else { return false }
            tokens.append(.init(range: NSRange(location: start, length: index - start), kind: kind))
            return true
        }
        let keywords: Set<String>
        switch language {
        case .swift: keywords = ["actor", "associatedtype", "async", "await", "break", "case", "catch", "class", "continue", "defer", "deinit", "do", "else", "enum", "extension", "false", "for", "func", "guard", "if", "import", "in", "init", "let", "nil", "private", "protocol", "public", "return", "self", "static", "struct", "subscript", "switch", "throw", "throws", "true", "try", "typealias", "var", "while"]
        case .python: keywords = ["and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except", "False", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "None", "nonlocal", "not", "or", "pass", "raise", "return", "True", "try", "while", "with", "yield"]
        case .starlark: keywords = ["and", "break", "continue", "def", "elif", "else", "for", "if", "in", "lambda",
            "load", "not", "or", "pass", "return"]
        case .gdScript: keywords = ["and", "as", "assert", "await", "break", "breakpoint", "class", "class_name", "const",
            "continue", "elif", "else", "enum", "extends", "for", "func", "if", "in", "is", "match", "not", "or", "pass",
            "preload", "return", "self", "signal", "static", "super", "var", "when", "while", "yield"]
        case .json, .jsonc, .json5, .jsonLines: keywords = ["true", "false", "null"]
        case .javascript, .typescript:
            let shared: Set<String> = ["as", "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "declare", "default", "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for", "from", "function", "if", "implements", "import", "in", "instanceof", "interface", "let", "new", "null", "of", "private", "protected", "public", "readonly", "return", "static", "super", "switch", "this", "throw", "true", "try", "type", "typeof", "undefined", "var", "void", "while", "yield"]
            keywords = language == .typescript ? shared.union(["abstract", "namespace"]) : shared
        case .rust: keywords = ["as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self", "static", "struct", "super", "trait", "true", "type", "union", "unsafe", "use", "where", "while"]
        case .go: keywords = ["break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func", "go", "goto", "if", "import", "interface", "map", "package", "range", "return", "select", "struct", "switch", "type", "var"]
        case .kotlin: keywords = ["as", "break", "catch", "class", "continue", "do", "else", "finally", "for", "fun", "if", "import", "in", "interface", "is", "object", "package", "return", "super", "this", "throw", "try", "typealias", "val", "var", "when", "while"]
        case .dart: keywords = ["abstract", "as", "assert", "async", "await", "base", "break", "case", "catch", "class",
            "const", "continue", "covariant", "deferred", "do", "else", "enum", "export", "extends", "extension", "external",
            "factory", "final", "finally", "for", "get", "hide", "if", "implements", "import", "in", "interface", "is", "late",
            "library", "mixin", "new", "on", "operator", "part", "required", "rethrow", "return", "sealed", "set", "show",
            "static", "super", "switch", "sync", "this", "throw", "try", "type", "typedef", "var", "void", "when", "while",
            "with", "yield"]
        case .java: keywords = ["abstract", "assert", "break", "case", "catch", "class", "const", "continue", "default", "do", "else", "enum", "extends", "final", "finally", "for", "goto", "if", "implements", "import", "instanceof", "interface", "native", "new", "package", "permits", "private", "protected", "public", "record", "return", "sealed", "static", "strictfp", "super", "switch", "synchronized", "this", "throw", "throws", "transient", "try", "var", "void", "volatile", "while", "yield"]
        case .shell: keywords = ["case", "do", "done", "elif", "else", "esac", "fi", "for", "function", "if", "in", "select", "then", "until", "while"]
        case .sql: keywords = ["all", "alter", "and", "as", "asc", "begin", "between", "by", "case", "check", "column", "commit", "concurrently", "constraint", "create", "cross", "database", "default", "delete", "desc", "distinct", "drop", "else", "end", "except", "exists", "false", "foreign", "from", "full", "function", "group", "having", "if", "in", "index", "inner", "insert", "intersect", "into", "is", "join", "key", "language", "left", "like", "limit", "materialized", "not", "null", "offset", "on", "or", "order", "outer", "primary", "procedure", "recursive", "references", "replace", "returning", "returns", "right", "rollback", "schema", "select", "set", "table", "temp", "temporary", "then", "true", "type", "union", "unique", "unlogged", "update", "using", "values", "view", "when", "where", "with"]
        case .toml: keywords = ["true", "false", "inf", "nan"]
        case .protobuf: keywords = ["syntax", "edition", "package", "import", "option", "public", "weak", "local", "export",
            "message", "enum", "service", "rpc", "returns", "stream", "oneof", "map", "optional", "required", "repeated",
            "reserved", "extensions", "extend", "group", "to", "max"]
        case .plain, .goModule, .goWorkspace, .css, .scss, .less, .yaml, .html, .xml, .astro, .vue, .svelte, .zig, .zon, .nix, .markdown, .dockerfile, .makefile, .justfile, .cmake, .meson, .ninja, .kdl, .gherkin, .xcconfig, .xcodeProject, .ini, .systemdUnit, .desktopEntry, .gitConfig, .httpRequest, .hurl, .dotenv, .nginx, .r, .julia, .typst, .fish, .nushell, .cue, .windowsBatch, .webAssembly, .wgsl, .tcl, .systemVerilog, .vhdl, .pkl, .fortran, .prisma,
             .c, .cpp, .objectiveC, .objectiveCPP, .moduleMap, .graphql, .hcl, .csv, .tsv, .log, .patch, .gitIgnore, .gitAttributes, .javaProperties, .appleStrings, .editorConfig, .ruby, .perl, .lua, .elixir, .csharp, .powershell, .fsharp, .haskell, .ocaml, .latex, .bibtex, .asciidoc, .restructuredText, .gettext, .php, .sshConfig, .subRip, .webVTT, .iCalendar, .vCard, .groovy, .scala, .clojure, .edn: keywords = []
        }
        let literalWords = literals(for: language), typeWords = types(for: language)
        let slashComments = [.swift, .javascript, .typescript, .rust, .go, .kotlin, .java, .protobuf, .dart].contains(language)
        let nestedComments = [.swift, .rust, .sql, .kotlin, .dart].contains(language)
        let singleQuotes = [.python, .gdScript, .starlark, .javascript, .typescript, .shell, .sql, .toml, .go, .java, .protobuf].contains(language)
        let gdScript = language == .gdScript
        while index < units.count {
            let start = index, unit = units[index]
            let gdStringPrefix = gdScript && [38, 94, 114].contains(unit) && (at(index + 1, 34) || at(index + 1, 39))
            let rawDartString = language == .dart && unit == 114 && (at(index + 1, 34) || at(index + 1, 39))
                && (index == 0 || !letter(units[index - 1]) && !digit(units[index - 1]))
            if language == .kotlin && (unit == 34 || unit == 39 || unit == 96)
                || language == .dart && (unit == 34 || unit == 39 || rawDartString) {
                let dialect: EditorInterpolatedString.Dialect = language == .dart ? .dart : .kotlin
                switch EditorInterpolatedString.end(in: units, startingAt: index, dialect: dialect, cancelled: cancelled) {
                case .failure(let reason): return .plain(reason)
                case .success(let end):
                    if !advance(end - start) { return .plain(.cancelled) }
                    if !append(start, .string) { return .plain(.tokenBudget) }
                    continue
                }
            }
            if language == .swift && unit == 35 {
                var opening = index + 1
                while at(opening, 35) && opening - index < 256 { opening += 1 }
                let hashes = opening - index
                let regex = at(opening, 47)
                if regex || at(opening, 34) {
                    let delimiter = units[opening]
                    let width = !regex && at(opening + 1, 34) && at(opening + 2, 34) ? 3 : 1
                    if !advance(hashes + width) { return .plain(.cancelled) }
                    while index < units.count {
                        if !regex && width == 1 && at(index, 10) { break }
                        if at(index, 92) {
                            let escape = regex ? 1 : 1 + hashes
                            if regex || (0..<hashes).allSatisfy({ at(index + 1 + $0, 35) }) {
                                if !advance(min(escape + 1, units.count - index)) { return .plain(.cancelled) }
                                continue
                            }
                        }
                        if at(index, delimiter), (1..<width).allSatisfy({ at(index + $0, delimiter) }),
                           (0..<hashes).allSatisfy({ at(index + width + $0, 35) }) {
                            if !advance(width + hashes) { return .plain(.cancelled) }
                            break
                        }
                        if !advance() { return .plain(.cancelled) }
                    }
                    if !append(start, .string) { return .plain(.tokenBudget) }
                    continue
                }
            }
            // A Rust lifetime is not a quoted string. Raw/character literals
            // are handled before the general identifier and quote branches.
            if language == .rust && (unit == 114 || (unit == 98 || unit == 99) && at(index + 1, 114)) {
                var opening = index + (unit == 114 ? 1 : 2), hashes = 0
                while at(opening, 35) && hashes < 256 { opening += 1; hashes += 1 }
                if hashes < 256 && at(opening, 34) {
                    if !advance(opening - index + 1) { return .plain(.cancelled) }
                    while index < units.count {
                        if at(index, 34) && (0..<hashes).allSatisfy({ at(index + 1 + $0, 35) }) {
                            if !advance(hashes + 1) { return .plain(.cancelled) }
                            break
                        }
                        if !advance() { return .plain(.cancelled) }
                    }
                    if !append(start, .string) { return .plain(.tokenBudget) }
                    continue
                }
            }
            if language == .sql && unit == 36 {
                var end = index + 1
                if end < units.count && letter(units[end]) {
                    end += 1
                    while end < units.count && end - index <= 128 && (letter(units[end]) || digit(units[end])) { end += 1 }
                }
                if end - index > 128 { return .plain(.tokenBudget) }
                if at(end, 36) {
                    let delimiter = Array(units[index...end])
                    var closed = false
                    if !advance(delimiter.count) { return .plain(.cancelled) }
                    while index < units.count {
                        if index + delimiter.count <= units.count && delimiter.indices.allSatisfy({ units[index + $0] == delimiter[$0] }) {
                            if !advance(delimiter.count) { return .plain(.cancelled) }
                            closed = true
                            break
                        }
                        if !advance() { return .plain(.cancelled) }
                    }
                    if needsClosedSQL && !closed { return .plain(.incompleteSQL) }
                    if !append(start, .string) { return .plain(.tokenBudget) }
                    continue
                }
            }
            if language == .rust && unit == 39 {
                var end = index + 1
                if at(end, 92) {
                    end += 1
                    if at(end, 117) && at(end + 1, 123) {
                        end += 2
                        while end < units.count && end - index <= 16 && units[end] != 125 { end += 1 }
                        if at(end, 125) { end += 1 }
                    } else if at(end, 120) { end += 3 }
                    else { end += 1 }
                } else if end < units.count {
                    end += (0xD800...0xDBFF).contains(units[end]) && end + 1 < units.count ? 2 : 1
                }
                if at(end, 39) {
                    if !advance(end - index + 1) { return .plain(.cancelled) }
                    if !append(start, .string) { return .plain(.tokenBudget) }
                    continue
                }
            }
            let hashComment = unit == 35 && ([.python, .gdScript, .starlark, .toml].contains(language)
                || language == .dart && index == 0 && at(index + 1, 33)
                || language == .shell && (index == 0 || [9, 10, 32, 59].contains(units[index - 1])))
            if hashComment || slashComments && unit == 47 && at(index + 1, 47)
                || language == .sql && unit == 45 && at(index + 1, 45) {
                while index < units.count && units[index] != 10 && !((gdScript || language == .dart || language == .sql) && units[index] == 13) {
                    if !advance() { return .plain(.cancelled) }
                }
                if !append(start, .comment) { return .plain(.tokenBudget) }
            } else if (slashComments || language == .sql) && unit == 47 && at(index + 1, 42) {
                var depth = 1
                if !advance(2) { return .plain(.cancelled) }
                while index < units.count && depth > 0 {
                    if nestedComments && at(index, 47) && at(index + 1, 42) {
                        depth += 1
                        if depth > maximumCommentNesting { return .plain(.commentNesting) }
                        if !advance(2) { return .plain(.cancelled) }
                    } else if at(index, 42) && at(index + 1, 47) {
                        depth -= 1
                        if !advance(2) { return .plain(.cancelled) }
                    } else if !advance() { return .plain(.cancelled) }
                }
                if needsClosedSQL && depth != 0 { return .plain(.incompleteSQL) }
                if !append(start, .comment) { return .plain(.tokenBudget) }
            } else if unit == 34 || singleQuotes && unit == 39 || gdStringPrefix
                || language == .sql && (unit == 69 || unit == 101) && at(index + 1, 39)
                || [.javascript, .typescript, .shell, .go].contains(language) && unit == 96 {
                let isSQLEscapeString = language == .sql && (unit == 69 || unit == 101)
                if isSQLEscapeString || gdStringPrefix, !advance() { return .plain(.cancelled) }
                let quote = units[index]
                let triple = at(index + 1, quote) && at(index + 2, quote) && ([.swift, .python, .gdScript, .starlark, .toml].contains(language)
                    || language == .java && quote == 34 && EditorJavaLexical.textBlockStarts(units, at: index, cancelled: cancelled))
                let literal = [.toml, .shell].contains(language) && quote == 39 || language == .go && quote == 96
                let doubled = language == .sql
                var isClosed = false
                if !advance(triple ? 3 : 1) { return .plain(.cancelled) }
                while index < units.count {
                    if units[index] == 92 && !literal && (!doubled || isSQLEscapeString) {
                        if (language == .java || language == .protobuf), !triple, at(index + 1, 10) || at(index + 1, 13) {
                            if !advance() { return .plain(.cancelled) }
                            break
                        }
                        let continuedLine = gdScript && at(index + 1, 13) && at(index + 2, 10)
                        if !advance(min(continuedLine ? 3 : 2, units.count - index)) { return .plain(.cancelled) }
                    } else if doubled && units[index] == quote && at(index + 1, quote) {
                        if !advance(2) { return .plain(.cancelled) }
                    } else if !triple && quote != 96 && (units[index] == 10 || (gdScript || language == .protobuf) && units[index] == 13)
                                && ![.sql, .shell, .rust].contains(language) {
                        break
                    } else if units[index] == quote && (!triple || at(index + 1, quote) && at(index + 2, quote)) {
                        var closing = triple ? 3 : 1
                        // TOML allows one or two quote characters immediately
                        // before the triple delimiter of a multiline string.
                        if triple && language == .toml {
                            while closing < 5 && at(index + closing, quote) { closing += 1 }
                        }
                        if !advance(closing) { return .plain(.cancelled) }
                        isClosed = true
                        break
                    } else if !advance() { return .plain(.cancelled) }
                }
                var after = index
                if needsClosedSQL && !isClosed { return .plain(.incompleteSQL) }
                while after < units.count && [9, 10, 32].contains(units[after]) {
                    after += 1
                    if after % 256 == 0 && cancelled() { return .plain(.cancelled) }
                }
                let property = language == .json && after < units.count && units[after] == 58
                if !append(start, property || language == .sql && quote == 34 && isClosed ? .property : .string) { return .plain(.tokenBudget) }
            } else if gdScript, unit == 64, index + 1 < units.count, letter(units[index + 1]) {
                if !advance(2) { return .plain(.cancelled) }
                while index < units.count && (letter(units[index]) || digit(units[index])) {
                    if !advance() { return .plain(.cancelled) }
                }
                if stylesWords, !append(start, .keyword) { return .plain(.tokenBudget) }
            } else if letter(unit) {
                if !advance() { return .plain(.cancelled) }
                while index < units.count && (letter(units[index]) || digit(units[index]) || language == .sql && at(index, 36)) {
                    if !advance() { return .plain(.cancelled) }
                }
                guard stylesWords else { continue }
                let word = String(decoding: units[start..<index], as: UTF16.self)
                let normalized = language == .sql ? word.lowercased() : word
                let kind: TextSyntaxToken.Kind?
                if literalWords.contains(normalized) { kind = .literal }
                else if keywords.contains(normalized) { kind = .keyword }
                else if typeWords.contains(word) { kind = .type }
                else {
                    var after = index
                    while after < units.count && [9, 32].contains(units[after]) {
                        after += 1
                        if after % 256 == 0 && cancelled() { return .plain(.cancelled) }
                    }
                    kind = at(after, 40) ? .function : language == .sql ? .property : nil
                }
                if let kind, !append(start, kind) { return .plain(.tokenBudget) }
            } else if (gdScript || language == .dart) && (digit(unit) || unit == 46 && index + 1 < units.count && digit(units[index + 1])) {
                guard let end = EditorLexicalCursor.scriptNumberEnd(units, at: start, allowsBinary: gdScript,
                    cancelled: cancelled), advance(end - start) else {
                    return .plain(.cancelled)
                }
                if stylesWords, !append(start, .number) { return .plain(.tokenBudget) }
            } else if language == .java && (digit(unit) || unit == 46 && index + 1 < units.count && digit(units[index + 1])) {
                guard let end = EditorJavaLexical.numberEnd(units, at: start, cancelled: cancelled), advance(end - start) else {
                    return .plain(.cancelled)
                }
                if stylesWords, !append(start, .number) { return .plain(.tokenBudget) }
            } else if digit(unit) || unit == 45 && index + 1 < units.count && digit(units[index + 1]) {
                if !advance() { return .plain(.cancelled) }
                while index < units.count && (digit(units[index]) || [46, 43, 45, 69, 101, 88, 120].contains(units[index])) {
                    if !advance() { return .plain(.cancelled) }
                }
                if stylesWords, !append(start, .number) { return .plain(.tokenBudget) }
            } else {
                if !advance() { return .plain(.cancelled) }
                if language == .sql && !EditorLexicalCursor.white(unit), !append(start, .punctuation) {
                    return .plain(.tokenBudget)
                }
            }
        }
        return cancelled() ? .plain(.cancelled) : .tokens(tokens)
    }

    private static func literals(for language: TextSyntaxLanguage) -> Set<String> {
        switch language {
        case .swift: ["true", "false", "nil"]
        case .python, .starlark: ["True", "False", "None"]
        case .javascript, .typescript: ["true", "false", "null", "undefined"]
        case .rust: ["true", "false"]
        case .go: ["true", "false", "nil", "iota"]
        case .kotlin, .java, .dart, .gdScript: ["true", "false", "null"]
        case .sql: ["true", "false", "null"]
        case .toml: ["true", "false", "inf", "nan"]
        case .protobuf: ["true", "false", "inf", "nan"]
        case .json, .jsonc, .json5, .jsonLines: ["true", "false", "null"]
        case .plain, .goModule, .goWorkspace, .shell, .fish, .nushell, .cue, .css, .scss, .less, .yaml, .html, .xml, .astro, .vue, .svelte, .zig, .zon, .nix, .markdown, .dockerfile, .makefile, .justfile, .cmake, .meson, .ninja, .kdl, .gherkin, .xcconfig, .xcodeProject, .ini, .systemdUnit, .desktopEntry, .gitConfig, .httpRequest, .hurl, .dotenv, .nginx, .r, .julia, .typst, .windowsBatch, .webAssembly, .wgsl, .tcl, .systemVerilog, .vhdl, .pkl, .fortran, .prisma,
             .c, .cpp, .objectiveC, .objectiveCPP, .moduleMap, .graphql, .hcl, .csv, .tsv, .log, .patch, .gitIgnore, .gitAttributes, .javaProperties, .appleStrings, .editorConfig, .ruby, .perl, .lua, .elixir, .csharp, .powershell, .fsharp, .haskell, .ocaml, .latex, .bibtex, .asciidoc, .restructuredText, .gettext, .php, .sshConfig, .subRip, .webVTT, .iCalendar, .vCard, .groovy, .scala, .clojure, .edn: []
        }
    }
    private static func types(for language: TextSyntaxLanguage) -> Set<String> {
        switch language {
        case .swift: ["String", "Bool", "Int", "UInt", "Int64", "Double", "Float", "Data", "URL", "UUID", "Date", "Array", "Set", "Dictionary", "Optional", "Result", "Void", "Any", "Error"]
        case .python: ["str", "bool", "int", "float", "bytes", "list", "tuple", "dict", "set", "object"]
        case .gdScript: ["Array", "Callable", "Color", "Dictionary", "NodePath", "Object", "PackedByteArray", "Rect2", "Resource",
            "Signal", "String", "StringName", "Transform2D", "Transform3D", "Variant", "Vector2", "Vector2i", "Vector3", "Vector3i",
            "Vector4", "Vector4i", "bool", "float", "int", "void"]
        case .starlark: ["bool", "bytes", "dict", "float", "int", "list", "set", "str", "tuple"]
        case .javascript, .typescript: ["string", "boolean", "number", "bigint", "symbol", "unknown", "never", "Array", "Object", "String", "Number", "Boolean", "Promise", "Map", "Set", "Date", "Error"]
        case .rust: ["str", "String", "bool", "char", "u8", "u16", "u32", "u64", "usize", "i8", "i16", "i32", "i64", "isize", "f32", "f64", "Vec", "Option", "Result", "Self"]
        case .go: ["any", "bool", "byte", "comparable", "complex64", "complex128", "error", "float32", "float64", "int", "int8", "int16", "int32", "int64", "rune", "string", "uint", "uint8", "uint16", "uint32", "uint64", "uintptr"]
        case .kotlin: ["Any", "Array", "Boolean", "Byte", "Char", "Double", "Float", "Int", "List", "Long", "Map", "Nothing", "Result", "Set", "Short", "String", "Unit"]
        case .dart: ["bool", "double", "dynamic", "int", "num", "Future", "Iterable", "List", "Map", "Never",
            "Null", "Object", "Record", "Set", "Stream", "String", "Symbol"]
        case .java: ["boolean", "byte", "char", "double", "float", "int", "long", "short", "Boolean", "Class", "Double", "Exception", "Integer", "List", "Long", "Map", "Object", "Optional", "Set", "String", "Throwable"]
        case .protobuf: ["double", "float", "int32", "int64", "uint32", "uint64", "sint32", "sint64",
            "fixed32", "fixed64", "sfixed32", "sfixed64", "bool", "string", "bytes"]
        default: []
        }
    }

    /// Each code unit is consumed once apart from bounded token and trivia lookahead.
    private static func colorJSON(_ units: [UInt16], records: Bool, json5: Bool, cancelled: @Sendable () -> Bool) -> TextSyntaxResult {
        var tokens: [TextSyntaxToken] = []
        tokens.reserveCapacity(min(2048, units.count / 4))
        var index = 0, consumed = 0
        func at(_ offset: Int, _ unit: UInt16) -> Bool { offset < units.count && units[offset] == unit }
        func digit(_ unit: UInt16) -> Bool { (48...57).contains(unit) }
        func lineEnd(_ unit: UInt16) -> Bool { unit == 10 || unit == 13 || json5 && [0x2028, 0x2029].contains(unit) }
        func white(_ unit: UInt16) -> Bool {
            unit == 9 || unit == 32 || lineEnd(unit) || json5 && ([11, 12, 0xFEFF].contains(unit)
                || UnicodeScalar(unit)?.properties.generalCategory == .spaceSeparator)
        }
        func boundary(_ unit: UInt16) -> Bool {
            white(unit) || [34, 44, 58, 91, 93, 123, 125, 47].contains(unit) || json5 && unit == 39
        }
        func advance(_ count: Int = 1) -> Bool {
            index += count; consumed += count
            if consumed >= 256 { consumed = 0; return !cancelled() }
            return true
        }
        func append(_ start: Int, _ kind: TextSyntaxToken.Kind) -> Bool {
            guard tokens.count < maximumTokens else { return false }
            tokens.append(.init(range: .init(location: start, length: index - start), kind: kind))
            return true
        }
        // A JSONC key can be separated from its colon by comments. Look ahead
        // without consuming the comments' own tokens; each skipped unit is
        // visited at most once here and once by the main pass.
        func followedByColon(_ start: Int) -> Bool? {
            var cursor = start, checked = 0
            func step(_ count: Int = 1) -> Bool {
                cursor += count; checked += count
                if checked >= 256 { checked = 0; return !cancelled() }
                return true
            }
            while cursor < units.count {
                if records && (at(cursor, 10) || at(cursor, 13)) { return false }
                if white(units[cursor]) {
                    if !step() { return nil }
                } else if at(cursor, 47) && (at(cursor + 1, 47) || at(cursor + 1, 42)) {
                    if records { return false }
                    let block = at(cursor + 1, 42)
                    if !step(2) { return nil }
                    while cursor < units.count {
                        if block && at(cursor, 42) && at(cursor + 1, 47) {
                            if !step(2) { return nil }; break
                        }
                        if !block && lineEnd(units[cursor]) { break }
                        if !step() { return nil }
                    }
                } else { return at(cursor, 58) }
            }
            return false
        }
        while index < units.count {
            let start = index, unit = units[index]
            if white(unit) {
                if !advance() { return .plain(.cancelled) }
            } else if [44, 58, 91, 93, 123, 125].contains(unit) {
                if !advance() { return .plain(.cancelled) }
                if !append(start, .punctuation) { return .plain(.tokenBudget) }
            } else if unit == 47 && (at(index + 1, 47) || at(index + 1, 42)) {
                let block = at(index + 1, 42)
                if !advance(2) { return .plain(.cancelled) }
                while index < units.count {
                    if block && at(index, 42) && at(index + 1, 47) {
                        if !advance(2) { return .plain(.cancelled) }; break
                    }
                    if (!block || records) && lineEnd(units[index]) { break }
                    if !advance() { return .plain(.cancelled) }
                }
                if !append(start, .comment) { return .plain(.tokenBudget) }
            } else if unit == 34 || json5 && unit == 39 {
                if !advance() { return .plain(.cancelled) }
                var closed = false
                while index < units.count {
                    if units[index] == 10 || units[index] == 13 { break }
                    if units[index] == 92 {
                        // Escaped quotes/backslashes stay inside their string.
                        if records && (at(index + 1, 10) || at(index + 1, 13)) {
                            if !advance() { return .plain(.cancelled) }; break
                        }
                        let continuedCRLF = json5 && at(index + 1, 13) && at(index + 2, 10)
                        if !advance(min(continuedCRLF ? 3 : 2, units.count - index)) { return .plain(.cancelled) }
                    } else if units[index] == unit {
                        if !advance() { return .plain(.cancelled) }; closed = true; break
                    } else if !advance() { return .plain(.cancelled) }
                }
                guard let property = closed ? followedByColon(index) : false else { return .plain(.cancelled) }
                if !append(start, property ? .property : .string) { return .plain(.tokenBudget) }
            } else {
                // Consume an entire bare lexeme before deciding its role, so
                // 01, 1e+, trueish or a partial edit cannot look like a valid
                // number/literal prefix followed by unrelated colored text.
                if !advance() { return .plain(.cancelled) }
                while index < units.count && !boundary(units[index]) {
                    if !advance() { return .plain(.cancelled) }
                }
                let word = units[start..<index]
                if json5 && (EditorLexicalCursor.asciiIdentifierStart(unit) || unit == 36 || unit == 92 || unit >= 128) {
                    guard let property = followedByColon(index) else { return .plain(.cancelled) }
                    if property {
                        if !append(start, .property) { return .plain(.tokenBudget) }
                        continue
                    }
                }
                let signed = unit == 45 || json5 && unit == 43
                let magnitude = signed ? word.dropFirst() : word
                if word.elementsEqual([116, 114, 117, 101])
                    || word.elementsEqual([102, 97, 108, 115, 101])
                    || word.elementsEqual([110, 117, 108, 108])
                    || json5 && (magnitude.elementsEqual("Infinity".utf16) || magnitude.elementsEqual("NaN".utf16)) {
                    if !append(start, .literal) { return .plain(.tokenBudget) }
                } else if digit(unit) || signed || json5 && unit == 46 {
                    var cursor = start, valid = true, checked = 0
                    func step() -> Bool {
                        cursor += 1; checked += 1
                        if checked >= 256 { checked = 0; return !cancelled() }
                        return true
                    }
                    if signed, !step() { return .plain(.cancelled) }
                    if json5, at(cursor, 48), at(cursor + 1, 120) || at(cursor + 1, 88) {
                        if !step() || !step() { return .plain(.cancelled) }
                        let first = cursor
                        while cursor < index && (digit(units[cursor]) || (65...70).contains(units[cursor]) || (97...102).contains(units[cursor])) {
                            if !step() { return .plain(.cancelled) }
                        }
                        if cursor > first && cursor == index && !append(start, .number) { return .plain(.tokenBudget) }
                        continue
                    }
                    let leadingPoint = json5 && at(cursor, 46)
                    if at(cursor, 48) {
                        if !step() { return .plain(.cancelled) }
                    } else if cursor < index && (49...57).contains(units[cursor]) {
                        repeat { if !step() { return .plain(.cancelled) } }
                        while cursor < index && digit(units[cursor])
                    } else { valid = leadingPoint }
                    if valid && cursor < index && at(cursor, 46) {
                        if !step() { return .plain(.cancelled) }
                        let first = cursor
                        while cursor < index && digit(units[cursor]) { if !step() { return .plain(.cancelled) } }
                        valid = cursor > first || json5 && !leadingPoint
                    }
                    if valid && cursor < index && (at(cursor, 69) || at(cursor, 101)) {
                        if !step() { return .plain(.cancelled) }
                        if at(cursor, 43) || at(cursor, 45) { if !step() { return .plain(.cancelled) } }
                        let first = cursor
                        while cursor < index && digit(units[cursor]) { if !step() { return .plain(.cancelled) } }
                        valid = cursor > first
                    }
                    if valid && cursor == index && !append(start, .number) { return .plain(.tokenBudget) }
                }
            }
        }
        return cancelled() ? .plain(.cancelled) : .tokens(tokens)
    }

}
