import ExplorerCore
import Foundation

/// Authored text formats only. A name does not prove that a particular file
/// passes the editor's access, text encoding, size or line checks.
enum EditorOpeningSupport {
    struct FileType: Identifiable, Equatable, Sendable {
        let fileExtension: String
        let title: String
        var filenames: [String] = []
        var recommendedOpening: EditorOpeningTarget = .traverse
        var id: String { fileExtension }
        var sampleFilename: String { filenames.first ?? "Generated." + fileExtension }
        var matchLabel: String { filenames.isEmpty ? "." + fileExtension : filenames.joined(separator: ", ") }
    }
    static let fileTypes: [FileType] = [
        .init(fileExtension: "adoc", title: "AsciiDoc source"),
        .init(fileExtension: "asciidoc", title: "AsciiDoc source"),
        .init(fileExtension: "astro", title: "Astro component"),
        .init(fileExtension: "atom", title: "Atom feed", recommendedOpening: .systemDefault),
        .init(fileExtension: "babelrc", title: "Babel configuration", filenames: [".babelrc"]),
        .init(fileExtension: "bash", title: "Bash"),
        .init(fileExtension: "bat", title: "Windows batch script"),
        .init(fileExtension: "cmd", title: "Windows command script"),
        .init(fileExtension: "bib", title: "BibTeX bibliography"),
        .init(fileExtension: "c", title: "C source"),
        .init(fileExtension: "modulemap", title: "Clang module map"),
        .init(fileExtension: "cc", title: "C++ source"),
        .init(fileExtension: "cfg", title: "Configuration"),
        .init(fileExtension: "cjs", title: "JavaScript"),
        .init(fileExtension: "clj", title: "Clojure source"),
        .init(fileExtension: "cljc", title: "Shared Clojure source"),
        .init(fileExtension: "cljs", title: "ClojureScript source"),
        .init(fileExtension: "cls", title: "LaTeX document class"),
        .init(fileExtension: "cmake", title: "CMake files", filenames: ["CMakeLists.txt"]),
        .init(fileExtension: "code-workspace", title: "VS Code workspace", recommendedOpening: .systemDefault),
        .init(fileExtension: "code-snippets", title: "VS Code snippets"),
        .init(fileExtension: "conf", title: "Configuration"),
        .init(fileExtension: "cpp", title: "C++ source"),
        .init(fileExtension: "cs", title: "C# source"),
        .init(fileExtension: "csproj", title: "C# project", recommendedOpening: .systemDefault),
        .init(fileExtension: "css", title: "CSS"),
        .init(fileExtension: "csx", title: "C# script"),
        .init(fileExtension: "csv", title: "Comma-separated text"),
        .init(fileExtension: "cue", title: "CUE configuration"),
        .init(fileExtension: "cts", title: "TypeScript"),
        .init(fileExtension: "cxx", title: "C++ source"),
        .init(fileExtension: "dart", title: "Dart source"),
        .init(fileExtension: "desktop", title: "Desktop entry"),
        .init(fileExtension: "lua", title: "Lua source"),
        .init(fileExtension: "diff", title: "Unified diff"),
        .init(fileExtension: "directory", title: "Desktop directory entry"),
        .init(fileExtension: "editorconfig", title: "EditorConfig", filenames: [".editorconfig"]),
        .init(fileExtension: "edn", title: "EDN data"),
        .init(fileExtension: "entitlements", title: "App entitlements", recommendedOpening: .systemDefault),
        .init(fileExtension: "ex", title: "Elixir source"),
        .init(fileExtension: "exs", title: "Elixir script"),
        .init(fileExtension: "f03", title: "Fortran free-form source"),
        .init(fileExtension: "f08", title: "Fortran free-form source"),
        .init(fileExtension: "f90", title: "Fortran free-form source"),
        .init(fileExtension: "f95", title: "Fortran free-form source"),
        .init(fileExtension: "feature", title: "Gherkin feature"),
        .init(fileExtension: "fish", title: "fish shell source"),
        .init(fileExtension: "nu", title: "Nushell source"),
        .init(fileExtension: "fs", title: "F# source"),
        .init(fileExtension: "fsi", title: "F# signature"),
        .init(fileExtension: "fsproj", title: "F# project", recommendedOpening: .systemDefault),
        .init(fileExtension: "fsx", title: "F# script"),
        .init(fileExtension: "gd", title: "Godot GDScript"),
        .init(fileExtension: "gemspec", title: "RubyGems specification"),
        .init(fileExtension: "geojson", title: "GeoJSON", recommendedOpening: .systemDefault),
        .init(fileExtension: "go", title: "Go source"),
        .init(fileExtension: "gomodule", title: "Go module manifest", filenames: ["go.mod"]),
        .init(fileExtension: "goworkspace", title: "Go workspace manifest", filenames: ["go.work"]),
        .init(fileExtension: "gosums", title: "Go module checksums", filenames: ["go.sum", "go.work.sum"]),
        .init(fileExtension: "gradle", title: "Gradle Groovy build script"),
        .init(fileExtension: "scala", title: "Scala source"),
        .init(fileExtension: "sbt", title: "sbt build source"),
        .init(fileExtension: "gpx", title: "GPX source", recommendedOpening: .systemDefault),
        .init(fileExtension: "gql", title: "GraphQL document"),
        .init(fileExtension: "graphql", title: "GraphQL document"),
        .init(fileExtension: "graphqls", title: "GraphQL schema"),
        .init(fileExtension: "groovy", title: "Groovy source", filenames: ["Jenkinsfile"]),
        .init(fileExtension: "bzl", title: "Starlark source"),
        .init(fileExtension: "star", title: "Starlark source"),
        .init(fileExtension: "bazel", title: "Bazel build files",
            filenames: ["BUILD", "BUILD.bazel", "WORKSPACE", "WORKSPACE.bazel", "MODULE.bazel", "REPO.bazel"]),
        .init(fileExtension: "h", title: "C / Objective-C header"),
        .init(fileExtension: "hcl", title: "HCL configuration"),
        .init(fileExtension: "hh", title: "C++ header"),
        .init(fileExtension: "hpp", title: "C++ header"),
        .init(fileExtension: "hs", title: "Haskell source"),
        .init(fileExtension: "htm", title: "HTML source"),
        .init(fileExtension: "html", title: "HTML source"),
        .init(fileExtension: "http", title: "HTTP requests"),
        .init(fileExtension: "hurl", title: "Hurl requests"),
        .init(fileExtension: "hxx", title: "C++ header"),
        .init(fileExtension: "ics", title: "iCalendar source", recommendedOpening: .systemDefault),
        .init(fileExtension: "ini", title: "INI configuration"),
        .init(fileExtension: "ipynb", title: "Jupyter notebook", recommendedOpening: .systemDefault),
        .init(fileExtension: "java", title: "Java source"),
        .init(fileExtension: "jl", title: "Julia source"),
        .init(fileExtension: "js", title: "JavaScript"),
        .init(fileExtension: "json", title: "JSON"),
        .init(fileExtension: "json5", title: "JSON5"),
        .init(fileExtension: "jsonc", title: "JSON with comments"),
        .init(fileExtension: "jsonl", title: "JSON Lines"),
        .init(fileExtension: "jsx", title: "JavaScript"),
        .init(fileExtension: "just", title: "Just command recipes", filenames: ["justfile", ".justfile"]),
        .init(fileExtension: "kml", title: "KML source", recommendedOpening: .systemDefault),
        .init(fileExtension: "kdl", title: "KDL document"),
        .init(fileExtension: "kt", title: "Kotlin source"),
        .init(fileExtension: "kts", title: "Kotlin script"),
        .init(fileExtension: "less", title: "Less"),
        .init(fileExtension: "log", title: "Text log"),
        .init(fileExtension: "m", title: "Objective-C source"),
        .init(fileExtension: "mak", title: "Makefile"),
        .init(fileExtension: "markdown", title: "Markdown"),
        .init(fileExtension: "md", title: "Markdown"),
        .init(fileExtension: "mdown", title: "Markdown"),
        .init(fileExtension: "mjs", title: "JavaScript"),
        .init(fileExtension: "mk", title: "Makefile"),
        .init(fileExtension: "mkd", title: "Markdown"),
        .init(fileExtension: "ml", title: "OCaml source"),
        .init(fileExtension: "mli", title: "OCaml interface"),
        .init(fileExtension: "mm", title: "Objective-C++ source"),
        .init(fileExtension: "mts", title: "TypeScript"),
        .init(fileExtension: "ndjson", title: "Newline-delimited JSON"),
        .init(fileExtension: "nix", title: "Nix source"),
        .init(fileExtension: "patch", title: "Patch"),
        .init(fileExtension: "php", title: "PHP source"),
        .init(fileExtension: "phtml", title: "PHP template"),
        .init(fileExtension: "pkl", title: "Pkl source", filenames: ["PklProject"]),
        .init(fileExtension: "prisma", title: "Prisma schema or contract"),
        .init(fileExtension: "pl", title: "Perl script"),
        .init(fileExtension: "pm", title: "Perl module"),
        .init(fileExtension: "plist", title: "Property list", recommendedOpening: .systemDefault),
        .init(fileExtension: "podspec", title: "CocoaPods specification"),
        .init(fileExtension: "po", title: "Gettext translation catalog"),
        .init(fileExtension: "pot", title: "Gettext translation template", recommendedOpening: .systemDefault),
        .init(fileExtension: "proto", title: "Protocol Buffers schema"),
        .init(fileExtension: "props", title: "MSBuild properties", recommendedOpening: .systemDefault),
        .init(fileExtension: "properties", title: "Java properties"),
        .init(fileExtension: "ps1", title: "PowerShell script"),
        .init(fileExtension: "psd1", title: "PowerShell data"),
        .init(fileExtension: "psm1", title: "PowerShell module"),
        .init(fileExtension: "psgi", title: "Perl PSGI application"),
        .init(fileExtension: "py", title: "Python"),
        .init(fileExtension: "pyw", title: "Python"),
        .init(fileExtension: "pyi", title: "Python type stub"),
        .init(fileExtension: "qmd", title: "Quarto document"),
        .init(fileExtension: "r", title: "R source", filenames: [".Rprofile"]),
        .init(fileExtension: "rake", title: "Rake tasks", filenames: ["Rakefile"]),
        .init(fileExtension: "rb", title: "Ruby source", filenames: ["Gemfile", "Guardfile", "Brewfile", "Podfile", "Fastfile", "Vagrantfile"]),
        .init(fileExtension: "rbi", title: "Sorbet Ruby interface"),
        .init(fileExtension: "resx", title: ".NET resources", recommendedOpening: .systemDefault),
        .init(fileExtension: "rest", title: "HTTP requests"),
        .init(fileExtension: "rmd", title: "R Markdown"),
        .init(fileExtension: "rs", title: "Rust"),
        .init(fileExtension: "rst", title: "reStructuredText source"),
        .init(fileExtension: "rss", title: "RSS feed", recommendedOpening: .systemDefault),
        .init(fileExtension: "scss", title: "SCSS"),
        .init(fileExtension: "sh", title: "Shell"),
        .init(fileExtension: "slnf", title: "Visual Studio solution filter", recommendedOpening: .systemDefault),
        .init(fileExtension: "slnx", title: "Visual Studio XML solution", recommendedOpening: .systemDefault),
        .init(fileExtension: "sql", title: "SQL"),
        .init(fileExtension: "srt", title: "SubRip subtitles"),
        .init(fileExtension: "strings", title: "Apple localization strings", recommendedOpening: .systemDefault),
        .init(fileExtension: "storyboard", title: "Interface Builder storyboard", recommendedOpening: .systemDefault),
        .init(fileExtension: "svelte", title: "Svelte component"),
        .init(fileExtension: "stringsdict", title: "Localized strings dictionary", recommendedOpening: .systemDefault),
        .init(fileExtension: "sty", title: "LaTeX package"),
        .init(fileExtension: "svg", title: "SVG source", recommendedOpening: .systemDefault),
        .init(fileExtension: "swift", title: "Swift"),
        .init(fileExtension: "swiftinterface", title: "Swift module interface"),
        .init(fileExtension: "swiftresolved", title: "Swift package resolution", filenames: ["Package.resolved"]),
        .init(fileExtension: "targets", title: "MSBuild targets", recommendedOpening: .systemDefault),
        .init(fileExtension: "tcl", title: "Tcl source"),
        .init(fileExtension: "v", title: "Verilog source"),
        .init(fileExtension: "vh", title: "Verilog header"),
        .init(fileExtension: "sv", title: "SystemVerilog source"),
        .init(fileExtension: "svh", title: "SystemVerilog header"),
        .init(fileExtension: "vhdl", title: "VHDL source"),
        .init(fileExtension: "tex", title: "LaTeX source"),
        .init(fileExtension: "text", title: "Plain text"),
        .init(fileExtension: "tf", title: "Terraform configuration"),
        .init(fileExtension: "tfvars", title: "Terraform variable definitions"),
        .init(fileExtension: "tofu", title: "OpenTofu configuration"),
        .init(fileExtension: "toml", title: "TOML"),
        .init(fileExtension: "ts", title: "TypeScript"),
        .init(fileExtension: "tsv", title: "Tab-separated text"),
        .init(fileExtension: "typ", title: "Typst source"),
        .init(fileExtension: "tsx", title: "TypeScript"),
        .init(fileExtension: "txt", title: "Plain text"),
        .init(fileExtension: "vbproj", title: "Visual Basic project", recommendedOpening: .systemDefault),
        .init(fileExtension: "vcard", title: "vCard source", recommendedOpening: .systemDefault),
        .init(fileExtension: "vcf", title: "vCard source", recommendedOpening: .systemDefault),
        .init(fileExtension: "vcxproj", title: "Visual C++ project", recommendedOpening: .systemDefault),
        .init(fileExtension: "vue", title: "Vue single-file component"),
        .init(fileExtension: "vtt", title: "WebVTT subtitles"),
        .init(fileExtension: "wast", title: "WebAssembly scripts"),
        .init(fileExtension: "wat", title: "WebAssembly text"),
        .init(fileExtension: "webmanifest", title: "Web app manifest"),
        .init(fileExtension: "wgsl", title: "WebGPU shader"),
        .init(fileExtension: "xcconfig", title: "Xcode build configuration"),
        .init(fileExtension: "xcprivacy", title: "App privacy manifest", recommendedOpening: .systemDefault),
        .init(fileExtension: "xcproj", title: "Xcode JSON project", recommendedOpening: .systemDefault),
        .init(fileExtension: "pbxproj", title: "Xcode OpenStep project", recommendedOpening: .systemDefault),
        .init(fileExtension: "xcscheme", title: "Xcode scheme", recommendedOpening: .systemDefault),
        .init(fileExtension: "xcstrings", title: "Xcode string catalog", recommendedOpening: .systemDefault),
        .init(fileExtension: "xctestplan", title: "Xcode test plan", recommendedOpening: .systemDefault),
        .init(fileExtension: "xcworkspacedata", title: "Xcode workspace contents", recommendedOpening: .systemDefault),
        .init(fileExtension: "xhtml", title: "XHTML source", recommendedOpening: .systemDefault),
        .init(fileExtension: "xib", title: "Interface Builder document", recommendedOpening: .systemDefault),
        .init(fileExtension: "xml", title: "XML source"),
        .init(fileExtension: "yaml", title: "YAML"),
        .init(fileExtension: "yml", title: "YAML"),
        .init(fileExtension: "zig", title: "Zig source"),
        .init(fileExtension: "zon", title: "Zig Object Notation"),
        .init(fileExtension: "zsh", title: "Zsh"),
        .init(fileExtension: "dockerfile", title: "Container build files", filenames: ["Dockerfile", "Containerfile"]),
        .init(fileExtension: "makefile", title: "Makefiles", filenames: ["Makefile", "GNUmakefile"]),
        .init(fileExtension: "meson", title: "Meson files", filenames: ["meson.build", "meson.options", "meson_options.txt"]),
        .init(fileExtension: "ninja", title: "Ninja build files"),
        .init(fileExtension: "gitconfig", title: "Git configuration", filenames: [".gitignore", ".gitattributes", ".gitmodules", ".gitconfig"]),
        .init(fileExtension: "shellprofile", title: "Shell profiles", filenames: [".profile", ".bashrc", ".bash_profile", ".zshrc", ".zprofile", ".zshenv", ".zlogin", ".zlogout"]),
        .init(fileExtension: "sshconfig", title: "OpenSSH configuration", filenames: ["ssh_config", "sshd_config"]),
        .init(fileExtension: "nginxconf", title: "nginx configuration", filenames: ["nginx.conf"]),
        .init(fileExtension: "env", title: "Environment files", filenames: [".env", ".env.local", ".env.development", ".env.production", ".env.test"]),
        .init(fileExtension: "readme", title: "Plain documentation", filenames: ["README", "LICENSE", "LICENCE", "NOTICE", "AUTHORS", "CHANGELOG", "COPYING"])
    ] + TextSyntaxLanguage.systemdUnitSuffixes.map { FileType(fileExtension: $0, title: "systemd unit") }
    private static let byExtension = Dictionary(uniqueKeysWithValues: fileTypes.map { ($0.fileExtension, $0) })
    private static let namedFamilies = Dictionary(uniqueKeysWithValues: fileTypes.flatMap { type in
        type.filenames.map { ($0.lowercased(), type.fileExtension) }
    })
    private static let projectSyntax: [String: TextSyntaxLanguage] = [
        "cargo.lock": .toml, "uv.lock": .toml, "pipfile": .toml, "pipfile.lock": .json,
        "tsconfig.json": .jsonc, "jsconfig.json": .jsonc, ".babelrc.json": .json5, "babel.config.json": .json5,
        ".gitignore": .gitIgnore, ".gitattributes": .gitAttributes, ".gitmodules": .gitConfig
    ]
    static let extensions = Set(byExtension.keys)

    static func additionalTypes(in preferences: EditorPreferences) -> [FileType] {
        preferences.openingRules.map(\.fileExtension).filter { !extensions.contains($0) }.sorted().map { key in
            .init(fileExtension: key, title: ".\(key) files")
        }
    }

    /// A finite name family shares the existing file-type preference key. No
    /// content read, wildcard execution or stored-rule migration is involved.
    static func key(forFilename name: String) -> String? {
        guard validFilename(name) else { return nil }
        if AutomaticMetadataPolicy.isEnvironmentFile(name) { return "env" }
        let lower = name.lowercased()
        if lower.hasSuffix(".nginx.conf") { return "nginxconf" }
        return namedFamilies[lower] ?? EditorPreferences.extensionKey((name as NSString).pathExtension)
    }

    /// An explicitly opened provider draft still uses its bounded text decoder.
    /// Extensionless names can start in plain text and receive a language suggestion.
    static func supportsExplicitTextDraft(forFilename name: String) -> Bool {
        guard validFilename(name), name != ".", name != ".." else { return false }
        if let key = key(forFilename: name) { return extensions.contains(key) }
        return (name as NSString).pathExtension.isEmpty
    }

    private static func validFilename(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 1024 && !name.contains("/") && !name.utf8.contains(0)
    }
    static func recommendedTarget(for key: String) -> EditorOpeningTarget {
        byExtension[key]?.recommendedOpening ?? .systemDefault
    }

    static func inlineSourceLanguage(forFilename name: String) -> TextSyntaxLanguage? {
        if let language = projectSyntax[name.lowercased()] { return language }
        guard let key = key(forFilename: name), extensions.contains(key) else { return nil }
        switch key {
        case "txt", "env", "gitconfig", "shellprofile", "http", "rest", "hurl", "nginxconf", "ipynb", "ics", "vcf", "vcard", "pbxproj": return nil
        default: return syntax(for: key)
        }
    }

    static func syntax(forFilename name: String) -> TextSyntaxLanguage {
        let normalized = name.lowercased()
        if let language = projectSyntax[normalized] { return language }
        return syntax(for: key(forFilename: name))
    }

    static func syntax(for key: String?) -> TextSyntaxLanguage {
        switch key {
        case "dockerfile": .dockerfile
        case "makefile": .makefile
        case "shellprofile": .shell
        case "swiftresolved": .json
        case "babelrc": .json5
        default: .inferred(extension: key ?? "")
        }
    }
}
