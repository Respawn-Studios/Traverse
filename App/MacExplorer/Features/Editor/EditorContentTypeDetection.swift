@_spi(ApplicationOwnership) import FileOperations
import Foundation

extension TextSyntaxLanguage {
    /// The caller has already opened the text. A bounded sample supplies a
    /// suggestion only when the format leaves a distinctive signature.
    static func detected(in text: String, cancelled: @Sendable () -> Bool = { false }) -> Self? {
        guard !cancelled() else { return nil }
        let sample = text.utf8.prefix(32 * 1024 + 1)
        let complete = sample.count <= 32 * 1024
        let document = String(decoding: sample.prefix(32 * 1024), as: UTF8.self)
        let body = document.first == "\u{feff}" ? document.dropFirst() : document[...]
        let leadingText = body.prefix(8_192)
        let head = String(leadingText)
        let first = head.split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: \.isNewline).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if first.hasPrefix("#!") {
            guard let command = shebangCommand(first) else { return nil }
            return interpreter(for: command)
        }
        if let declared = declaredFormat(in: head, first: first) { return declared }
        let trimmed = head.trimmingCharacters(in: .whitespacesAndNewlines)
        if complete, !cancelled(), let lead = trimmed.first,
           lead == "{" || lead == "[" || trimmed.hasPrefix("//") || trimmed.hasPrefix("/*") {
            if let grammar = LocalJSONCheck.containerGrammar(body, cancelled: cancelled) {
                return switch grammar {
                case .json: .json
                case .jsonc: .jsonc
                case .json5: .json5
                }
            }
            if lead == "{" || lead == "[",
               LocalJSONCheck.isJSONLineContainerSequence(document[...], cancelled: cancelled) {
                return cancelled() ? nil : .jsonLines
            }
        }
        guard !cancelled() else { return nil }
        let evidenceText: String
        let hasLabelledFence: Bool
        if head.contains("```") || head.contains("~~~") {
            // A truncated closing line cannot confirm the end of a fence.
            let sample = complete && leadingText.endIndex == body.endIndex ? head
                : head.lastIndex(where: \.isNewline).map { String(head[...$0]) } ?? ""
            guard let masked = EditorMarkdownSyntax.contentTypeSample(sample, cancelled: cancelled) else { return nil }
            evidenceText = masked.exterior
            hasLabelledFence = masked.hasLabelledFence
        } else {
            evidenceText = head
            hasLabelledFence = false
        }
        let evidence = NSRange(evidenceText.startIndex..<evidenceText.endIndex, in: evidenceText)
        var candidate: Self?
        for rule in contentRules {
            guard !cancelled() else { return nil }
            guard rule.expression.firstMatch(in: evidenceText, range: evidence) != nil else { continue }
            if let candidate, candidate != rule.language { return nil }
            candidate = rule.language
        }
        if let candidate { return candidate }
        if hasLabelledFence { return .markdown }
        return complete ? tabularFormat(in: body, cancelled: cancelled) : nil
    }

    private static func declaredFormat(in head: String, first: String) -> Self? {
        let prefix = head.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = prefix.prefix(256).lowercased()
        switch first.uppercased() {
        case "BEGIN:VCARD": return .vCard
        case "BEGIN:VCALENDAR": return .iCalendar
        case "[DESKTOP ENTRY]": return prefix.contains("\nType=") ? .desktopEntry : nil
        default: break
        }
        if first == "WEBVTT" || first.hasPrefix("WEBVTT ") || first.hasPrefix("WEBVTT\t") { return .webVTT }
        if ["<?php ", "<?php\t", "<?php\n", "<?php\r", "<?="].contains(where: lower.hasPrefix) { return .php }
        if ["<?xml ", "<?xml\t", "<?xml\n", "<?xml\r"].contains(where: lower.hasPrefix) { return .xml }
        if lower.hasPrefix("<!doctype html>") || lower.hasPrefix("<!doctype html ") { return .html }
        if first.hasPrefix("%YAML "), prefix.contains("\n---") { return .yaml }
        if first.hasPrefix("diff --git "), prefix.contains("\n--- ") && prefix.contains("\n+++ ") { return .patch }
        if first.hasPrefix("--- "), prefix.contains("\n+++ ") && prefix.contains("\n@@ ") { return .patch }
        return nil
    }

    private static func interpreter(for command: String) -> Self? {
        if let language = interpreters[command] { return language }
        for (name, language) in [("python", Self.python), ("lua", .lua)] where command.hasPrefix(name) {
            let version = command.utf8.dropFirst(name.utf8.count)
            if version.first.map({ (48...57).contains($0) }) == true,
               version.allSatisfy({ (48...57).contains($0) || $0 == 46 }) { return language }
        }
        return nil
    }

    private static let interpreters: [String: Self] = [
        "python": .python, "sh": .shell, "bash": .shell, "zsh": .shell, "ksh": .shell, "dash": .shell,
        "fish": .fish, "nu": .nushell, "groovy": .groovy, "scala": .scala, "scala-cli": .scala, "amm": .scala,
        "node": .javascript, "nodejs": .javascript, "bun": .javascript, "ts-node": .typescript, "tsx": .typescript,
        "ruby": .ruby, "perl": .perl, "dart": .dart, "elixir": .elixir, "pwsh": .powershell,
        "runghc": .haskell, "runhaskell": .haskell, "ocaml": .ocaml, "php": .php, "Rscript": .r,
        "julia": .julia, "lua": .lua, "luajit": .lua, "tclsh": .tcl, "wish": .tcl
    ]

    // Table text and prose can look alike. Require a named header, a stable
    // field count and structured values. Leave multiline and ambiguous CSV
    // alone instead of inferring a format from punctuation in a single line.
    private static func tabularFormat(in sample: Substring, cancelled: @Sendable () -> Bool) -> Self? {
        let lines = sample.split(whereSeparator: \.isNewline)
        guard (3...128).contains(lines.count), !sample.contains("\""), let header = lines.first else { return nil }
        let separator: Character = header.contains("\t") ? "\t" : ","
        let columns = header.split(separator: separator, omittingEmptySubsequences: false)
        guard (2...16).contains(columns.count), Set(columns).count == columns.count,
              columns.allSatisfy({ column in
                  column.first?.isLetter == true
                    && column.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
              }) else { return nil }
        for line in lines.dropFirst() {
            guard !cancelled() else { return nil }
            let values = line.split(separator: separator, omittingEmptySubsequences: false)
            guard values.count == columns.count, values.contains(where: { value in
                !value.isEmpty && value.utf8.count <= 32 && (Double(value)?.isFinite == true || value == "true" || value == "false")
            }) else { return nil }
        }
        return separator == "\t" ? .tsv : .csv
    }

    private struct Rule: Sendable {
        let language: TextSyntaxLanguage
        let expression: NSRegularExpression
    }

    // Multiline rules are anchored to declarations. Ambiguous C-family
    // expressions, prose, key/value fragments and incomplete drafts stay plain.
    private static let declarations: [(language: Self, pattern: String)] = [
        (.python, #"(?m)^(?:(?:async def |def )[A-Za-z_]\w*\([^{}\r\n]*\)(?:[ \t]*->[^:\r\n]+)?|class [A-Za-z_]\w*(?:\([^{}\r\n]*\))?)[ \t]*:[ \t]*(?:#[^\r\n]*)?\r?\n[ \t]+[^\s]"#),
        (.swift, #"(?m)^(?:import (?:SwiftUI|SwiftData|AppKit|UIKit)\b|(?:public )?(?:struct|enum|class) \w+: (?:View|ObservableObject|Sendable)\b[^\n{]*\{|(?:public )?func +\w+\([^\r\n]*\)(?: (?:async|throws))* *-> *(?:String|Int|Bool|Double|Void|some \w+) *\{)"#),
        (.rust, #"(?m)^(?:pub(?:\(crate\))? )?(?:async )?fn +\w+\([^\r\n]*\)(?: *-> *[^\r\n{]+)? *\{"#),
        (.go, #"(?m)^package +[a-z_]\w*[ \t]*\r?\n(?:[ \t]*\r?\n)*import[ \t]+(?:\(|")"#),
        (.goModule, #"(?m)^module +[^\s]+/[^\s]+[ \t]*\r?\n(?:[ \t]*\r?\n)*go +[0-9]+\.[0-9]+"#),
        (.goWorkspace, #"(?ms)\Ago +[0-9]+\.[0-9]+(?:\.[0-9]+)?\s+use\s+(?:\(|\./)"#),
        (.typescript, #"(?m)^(?:export )?(?:type +\w+ *= *[^;\r\n]+;|interface +\w+[^\r\n{]*\{\s+\w+\??: *(?:string|number|boolean|unknown|never)\b)"#),
        (.javascript, #"(?m)^(?:import +[^;\r\n]+ from ['"][^'"\r\n]+\.m?js['"]|(?:export )?const +\w+ *= *require\(['"][^'"\r\n]+['"]\) *;)"#),
        (.kotlin, #"(?m)^(?:fun +main\([^)]*\) *\{|(?:data|sealed|value) +class +\w+ *\((?:val|var) +\w+ *:)"#),
        (.java, #"(?m)^(?:import +java(?:x)?\.\w+(?:\.\w+|\.\*)*;|[ \t]*public static void main\(String *\[\] *\w+\))"#),
        (.csharp, #"(?m)^(?:using +System(?:\.\w+)*;|[ \t]*static async Task(?:<[^>]+>)? +Main\()"#),
        (.c, #"(?m)^#include[ \t]+<(?:stdio|stdlib|stdint|stdbool|unistd)\.h>[^\r\n]*\r?\n(?s:.{0,1500}?)\b(?:int\s+main\s*\(|printf\s*\()"#),
        (.cpp, #"(?m)^#include[ \t]+<(?:iostream|vector|string|memory|filesystem)>[^\r\n]*\r?\n(?s:.{0,1500}?)\bstd::\w+"#),
        (.objectiveC, #"(?m)^@(?:interface +\w+ *: *\w+|implementation +\w+)[^\r\n]*\r?\n(?s:.{0,2000}?)@end\b"#),
        (.moduleMap, #"(?m)^(?:framework )?module +\w+ *\{[ \t\r\n]+(?:umbrella )?header +""#),
        (.dart, #"(?m)^import +['"](?:dart:|package:)[^'"\r\n]+['"];"#),
        (.ruby, #"(?m)^(?:require(?:_relative)? +['"][^'"\r\n]+['"]|class +[A-Z]\w* *< *[A-Z]\w*)[ \t]*\r?\n(?s:.{0,1800}?)^[ \t]*def +\w+"#),
        (.lua, #"(?m)^local +function +\w+\([^\r\n]*\)[ \t]*\r?\n(?s:.{0,1200}?)^[ \t]*end\b"#),
        (.elixir, #"(?m)^defmodule +[A-Z]\w*(?:\.[A-Z]\w*)* +do\r?\n[ \t]+def +\w+"#),
        (.haskell, #"(?m)^module +[A-Z]\w*(?:\.[A-Z]\w*)* +(?:\([^)]*\) +)?where\b"#),
        (.ocaml, #"(?m)^(?:let rec +\w+ +\w+ *=|let +\(\) *=)[^\n]*\n(?s:.{0,1200}?)\b(?:match +\w+ +with|Printf\.\w+)"#),
        (.sql, #"(?im)^\s*(?:CREATE\s+(?:TEMP(?:ORARY)?\s+)?TABLE\s+(?:IF NOT EXISTS\s+)?[\w".]+\s*\(|(?:DELETE FROM|INSERT INTO)\s+[\w".]+[\s(][^;]+;|SELECT\s+[^;]+\s+FROM\s+[\w".]+[^;]*;)"#),
        (.protobuf, #"(?m)^\s*syntax\s*=\s*"(?:proto2|proto3)"\s*;"#),
        (.graphql, #"(?m)^(?:query|mutation|subscription)\s+\w+(?:\([^)]*\))?\s*\{\s+\w+[^{}]*\{"#),
        (.toml, #"(?m)^(?:\[\[[a-zA-Z_][\w.%-]*\]\]|\[package\])[ \t]*\r?\n[\w.-]+[ \t]*="#),
        (.hcl, #"(?m)^(?:resource|data) +"[\w-]+" +"[\w-]+" *\{[ \t\r\n]+[\w-]+[ \t]*="#),
        (.yaml, #"(?m)^---[ \t]*\r?\n[A-Za-z_][\w.-]*:[ \t]+[^\r\n]+\r?\n[A-Za-z_][\w.-]*:[ \t]*"#),
        (.markdown, #"(?m)^#{1,3} +[^\r\n]+\r?\n(?s:.{0,2400}?)(?:^ {0,3}(?:[*+-] +\[[ xX]\]|```[A-Za-z0-9_-]+)|\[[^\]\r\n]+\]\(https?://)"#),
        (.css, #"(?m)^(?::root|@media[^{\r\n]+) *\{\s+(?:--[\w-]+|[\w-]+)\s*:\s*[^;\r\n]+;"#),
        (.scss, #"(?m)^\$[\w-]+[ \t]*:[^\r\n]+;\r?\n(?s:.{0,1500}?)@(?:mixin|include|use) +"#),
        (.dockerfile, #"(?im)^FROM +[a-z0-9][a-z0-9./:_-]*(?: +AS +\w+)?[ \t]*\r?\n(?s:.{0,1500}?)^(?:RUN|COPY|WORKDIR|ENTRYPOINT) +"#),
        (.makefile, #"(?m)^(?:\.PHONY|\.DEFAULT_GOAL):?[ \t]*[=:]?[ \t]*[\w .-]+[ \t]*\r?\n(?s:.{0,1500}?)^[^#\s:][^:\r\n]*:[^\r\n]*\r?\n\t\S"#),
        (.cmake, #"(?im)^cmake_minimum_required[ \t]*\(version +[0-9]+\.[0-9]+[^\r\n]*\)"#),
        (.meson, #"(?m)^project\('[^'\n]+',\s*'(?:c|cpp|rust|vala|fortran)'[^\n]*\)"#),
        (.ninja, #"(?m)^ninja_required_version[ \t]*=[ \t]*\d+\.\d+"#),
        (.editorConfig, #"(?m)^root[ \t]*=[ \t]*true[ \t]*\r?\n(?:[ \t]*\r?\n)*\[[^\r\n]+\][ \t]*\r?\n(?:indent_style|indent_size|end_of_line|charset)[ \t]*="#),
        (.systemdUnit, #"(?ms)\A\[Unit\].{1,1536}?\r?\n\[Service\][ \t]*\r?\n.{0,1024}?^ExecStart="#),
        (.gitConfig, #"(?m)^\[remote +\"[^\r\n\"]+\"\][ \t]*\r?\n[ \t]+url[ \t]*=[^\r\n]+\r?\n[ \t]+fetch[ \t]*="#),
        (.sshConfig, #"(?im)^Host +[^\r\n]+\r?\n[ \t]+HostName +[^\r\n]+\r?\n[ \t]+(?:User|Port|IdentityFile) +"#),
        (.httpRequest, #"(?im)^(?:GET|POST|PUT|PATCH|DELETE|HEAD) +https?://\S+ +HTTP/(?:1\.[01]|2)(?:\r?$)"#),
        (.latex, #"(?m)^\\documentclass(?:\[[^\r\n\]]*\])?\{[^\r\n}]+\}"#),
        (.bibtex, #"(?im)^@(?:article|book|inproceedings|misc|thesis|online)\{\s*[\w:.-]+,\s*(?:author|title)\s*="#),
        (.asciidoc, #"(?m)^= +[^\r\n]+\r?\n(?s:.{0,1000}?)^:[\w-]+:[^\r\n]*\r?\n(?s:.{0,1200}?)^== +"#),
        (.restructuredText, #"(?m)^\.\. +(?:contents::|toctree::|code-block:: +[A-Za-z0-9_-]+)"#),
        (.gettext, #"(?m)^msgid +"[^\n]*"\r?\nmsgstr +"[^\n]*""#),
        (.subRip, #"(?m)^\d+\r?\n\d{2}:\d{2}:\d{2},\d{3} --> \d{2}:\d{2}:\d{2},\d{3}\r?\n\S"#),
        (.windowsBatch, #"(?im)^@echo[ \t]+off[ \t]*\r?$"#),
        (.webAssembly, #"(?m)^\s*\(module(?:\s+\$\w+)?\s+\((?:func|type|import|memory|export)\b"#),
        (.wgsl, #"(?m)^@(vertex|fragment|compute)\b[^\r\n]*(?:\r?\n[ \t]*|[ \t]+)fn +\w+\("#),
        (.vhdl, #"(?im)^library +ieee;\r?\nuse +ieee\.\w+\.all;"#),
        (.fortran, #"(?im)^program +\w+[ \t]*\r?\n[ \t]*implicit +none\b"#),
        (.prisma, #"(?m)^(?:generator|datasource) +\w+ *\{\s+provider\s*=\s*""#),
        (.gherkin, #"(?m)^Feature: +[^\r\n]+\r?\n(?s:.{0,1200}?)^[ \t]+Scenario(?: Outline)?: +"#),
        (.gdScript, #"(?m)^extends +(?:Node(?:2D|3D)?|CharacterBody[23]D|Control|Resource)\b[^\r\n]*\r?\n(?s:.{0,1000}?)^func +_\w+\("#),
        (.clojure, #"(?m)^\s*\(ns +[a-z][\w-]+\.[\w.-]+[^\r\n]*\r?\n(?s:.{0,1500}?)\((?:defn|defmacro)\b"#),
        (.scala, #"(?m)^object +[A-Z]\w* +extends +App *\{"#)
    ]

    private static let contentRules: [Rule] = declarations.compactMap { declaration in
        guard let expression = try? NSRegularExpression(pattern: declaration.pattern) else { return nil }
        return Rule(language: declaration.language, expression: expression)
    }

    var suggestedFilenameExtension: String? {
        switch self {
        case .plain, .gitIgnore, .gitAttributes: nil
        case .swift: "swift"
        case .python: "py"
        case .json: "json"
        case .jsonc: "jsonc"
        case .json5: "json5"
        case .jsonLines: "jsonl"
        case .javascript: "js"
        case .typescript: "ts"
        case .rust: "rs"
        case .shell: "sh"
        case .sql: "sql"
        case .toml: "toml"
        case .css: "css"
        case .scss: "scss"
        case .less: "less"
        case .yaml: "yaml"
        case .html: "html"
        case .xml: "xml"
        case .markdown: "md"
        case .dockerfile: "dockerfile"
        case .makefile: "mk"
        case .ini: "ini"
        case .c: "c"
        case .cpp: "cpp"
        case .objectiveC: "m"
        case .objectiveCPP: "mm"
        case .moduleMap: "modulemap"
        case .go: "go"
        case .goModule: "gomodule"
        case .goWorkspace: "goworkspace"
        case .kotlin: "kt"
        case .java: "java"
        case .graphql: "graphql"
        case .protobuf: "proto"
        case .hcl: "hcl"
        case .csv: "csv"
        case .tsv: "tsv"
        case .log: "log"
        case .patch: "patch"
        case .cmake: "cmake"
        case .xcconfig: "xcconfig"
        case .xcodeProject: "pbxproj"
        case .javaProperties: "properties"
        case .appleStrings: "strings"
        case .astro: "astro"
        case .vue: "vue"
        case .svelte: "svelte"
        case .zig: "zig"
        case .zon: "zon"
        case .nix: "nix"
        case .editorConfig: "editorconfig"
        case .ruby: "rb"
        case .perl: "pl"
        case .dart: "dart"
        case .lua: "lua"
        case .elixir: "exs"
        case .csharp: "cs"
        case .powershell: "ps1"
        case .fsharp: "fs"
        case .haskell: "hs"
        case .ocaml: "ml"
        case .latex: "tex"
        case .bibtex: "bib"
        case .asciidoc: "adoc"
        case .restructuredText: "rst"
        case .gettext: "po"
        case .php: "php"
        case .sshConfig: "sshconfig"
        case .systemdUnit: "service"
        case .desktopEntry: "desktop"
        case .gitConfig: "gitconfig"
        case .httpRequest: "http"
        case .hurl: "hurl"
        case .dotenv: "env"
        case .nginx: "nginxconf"
        case .r: "R"
        case .julia: "jl"
        case .typst: "typ"
        case .fish: "fish"
        case .cue: "cue"
        case .subRip: "srt"
        case .webVTT: "vtt"
        case .iCalendar: "ics"
        case .vCard: "vcf"
        case .justfile: "just"
        case .meson: "meson"
        case .kdl: "kdl"
        case .gherkin: "feature"
        case .nushell: "nu"
        case .groovy: "groovy"
        case .scala: "scala"
        case .clojure: "clj"
        case .edn: "edn"
        case .starlark: "bzl"
        case .gdScript: "gd"
        case .ninja: "ninja"
        case .windowsBatch: "bat"
        case .webAssembly: "wat"
        case .wgsl: "wgsl"
        case .tcl: "tcl"
        case .systemVerilog: "sv"
        case .vhdl: "vhdl"
        case .pkl: "pkl"
        case .fortran: "f90"
        case .prisma: "prisma"
        }
    }
}
