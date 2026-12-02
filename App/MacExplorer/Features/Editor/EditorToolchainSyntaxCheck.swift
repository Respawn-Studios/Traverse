import Foundation
@_spi(ApplicationOwnership) import LocalStorage

enum EditorToolchainSyntaxCheck: Int, CaseIterable, Sendable {
    case python = 12
    case swift = 13
    case bash = 14
    case c = 15
    case cpp = 16
    case javaScript = 17
    case ruby = 18
    case objectiveC = 19
    case objectiveCPP = 20
    case zsh = 21
    case javaScriptModule = 22
    case typeScriptModule = 23
    case javaScriptCommonJS = 24
    case typeScriptCommonJS = 25

    static func shellParser(filename: String, text: String) -> Self {
        let first = text.prefix(512).split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .first.map(String.init) ?? ""
        switch TextSyntaxLanguage.shebangCommand(first) {
        case "zsh": return .zsh
        case "bash", "sh", "ksh": return .bash
        default: break
        }
        let name = ((filename as NSString).lastPathComponent).lowercased()
        return name.hasSuffix(".zsh") || [".zshrc", ".zprofile", ".zshenv", ".zlogin", ".zlogout"].contains(name) ? .zsh : .bash
    }

    static func scriptParser(for language: TextSyntaxLanguage, filename: String) -> Self? {
        let suffix = (filename as NSString).pathExtension.lowercased()
        return switch (language, suffix) {
        case (.javascript, "mjs"): .javaScriptModule
        case (.javascript, "cjs"): .javaScriptCommonJS
        case (.javascript, "jsx"): nil
        case (.javascript, _): .javaScript
        case (.typescript, "ts"), (.typescript, "mts"): .typeScriptModule
        case (.typescript, "cts"): .typeScriptCommonJS
        default: nil
        }
    }

    var language: TextSyntaxLanguage {
        switch self {
        case .python: .python
        case .swift: .swift
        case .bash, .zsh: .shell
        case .c: .c
        case .cpp: .cpp
        case .javaScript, .javaScriptModule, .javaScriptCommonJS: .javascript
        case .typeScriptModule, .typeScriptCommonJS: .typescript
        case .ruby: .ruby
        case .objectiveC: .objectiveC
        case .objectiveCPP: .objectiveCPP
        }
    }

    var title: String {
        switch self {
        case .python: "Check with Python 3"
        case .swift: "Check with Swift Parser"
        case .bash: "Check with Bash Parser"
        case .zsh: "Check with Zsh Parser"
        case .c: "Check with Clang (C17)"
        case .cpp: "Check with Clang (C++20)"
        case .javaScript: "Check as a JavaScript Script"
        case .javaScriptModule: "Check as a JavaScript Module…"
        case .javaScriptCommonJS: "Check JavaScript CommonJS Syntax…"
        case .typeScriptModule: "Check TypeScript Module Syntax…"
        case .typeScriptCommonJS: "Check TypeScript CommonJS Syntax…"
        case .ruby: "Check with Ruby"
        case .objectiveC, .objectiveCPP: "Check with Clang (\(language.title))"
        }
    }

    var identifier: String { "editor-check-\(self)-toolchain" }

    var formatter: LocalEditorDraftFormatter? {
        switch self {
        case .swift: .swift
        case .c: .c
        case .cpp: .cpp
        case .objectiveC: .objectiveC
        case .objectiveCPP: .objectiveCPP
        default: nil
        }
    }

    var formatTitle: String { "Format \(language.title) Draft" }
    var formatSelectionTitle: String { "Format \(language.title) Selection" }
    var formatIdentifier: String { "editor-format-\(self)" }
    var formatterName: String { self == .swift ? "Apple Swift formatter" : "Apple Clang formatter" }

    var tool: LocalEditorSyntaxTool {
        switch self {
        case .python: .python
        case .swift: .swift
        case .bash: .bash
        case .zsh: .zsh
        case .c: .c
        case .cpp: .cpp
        case .javaScript: .javaScript
        case .javaScriptModule: .javaScriptModule
        case .typeScriptModule: .typeScriptModule
        case .javaScriptCommonJS: .javaScriptCommonJS
        case .typeScriptCommonJS: .typeScriptCommonJS
        case .ruby: .ruby
        case .objectiveC: .objectiveC
        case .objectiveCPP: .objectiveCPP
        }
    }

    var progress: String {
        switch self {
        case .python: "Checking Python syntax…"
        case .swift: "Parsing Swift syntax…"
        case .bash: "Parsing Bash syntax…"
        case .zsh: "Parsing Zsh syntax…"
        case .c, .cpp, .objectiveC, .objectiveCPP: "Checking \(language.title) with Clang…"
        case .javaScript: "Checking JavaScript with JavaScriptCore…"
        case .javaScriptModule: "Checking JavaScript module syntax with Node.js…"
        case .typeScriptModule: "Checking TypeScript module syntax with Node.js…"
        case .javaScriptCommonJS, .typeScriptCommonJS: "Checking CommonJS syntax with Node.js…"
        case .ruby: "Checking Ruby syntax…"
        }
    }

    var missingTool: String {
        switch self {
        case .python: "The Apple Python 3 tool isn’t available on this Mac."
        case .swift: "The Apple Swift parser isn’t available on this Mac."
        case .bash: "The Apple Bash parser isn’t available on this Mac."
        case .zsh: "The Apple Zsh parser isn’t available on this Mac."
        case .c, .cpp, .objectiveC, .objectiveCPP: "Apple Clang isn’t available on this Mac."
        case .javaScript: "The JavaScriptCore parser isn’t available on this Mac."
        case .javaScriptModule, .typeScriptModule, .javaScriptCommonJS, .typeScriptCommonJS: "Choose an installed, signed Node.js 24 executable."
        case .ruby: "The Apple Ruby tool isn’t available on this Mac."
        }
    }

    func reportTitle(version: String?, standard: LocalEditorSyntaxTool.ClangStandard? = nil,
                     pythonGrammar: LocalEditorSyntaxTool.PythonGrammar? = nil,
                     swiftLanguageMode: LocalEditorSyntaxTool.SwiftLanguageMode? = nil) -> String {
        if let standard { return "Clang \(standard.title) Check" }
        if let pythonGrammar { return "\(pythonGrammar.title) Grammar Check" }
        if let swiftLanguageMode { return "\(swiftLanguageMode.title) Parse Check" }
        return switch self {
        case .python: version.map { "Python \($0) Syntax Check" } ?? "Python Syntax Check"
        case .swift: "Swift Parse Check"
        case .bash: "Bash Parse Check"
        case .zsh: "Zsh Parse Check"
        case .c: "Clang C17 Check"
        case .cpp: "Clang C++20 Check"
        case .objectiveC, .objectiveCPP: "Clang \(language.title) Check"
        case .javaScript: "JavaScript Script Check"
        case .javaScriptModule: version.map { "JavaScript Module Check · Node.js \($0)" } ?? "JavaScript Module Check"
        case .typeScriptModule: version.map { "TypeScript Module Syntax · Node.js \($0)" } ?? "TypeScript Module Syntax"
        case .javaScriptCommonJS, .typeScriptCommonJS:
            version.map { "\(language.title) CommonJS Syntax · Node.js \($0)" } ?? "\(language.title) CommonJS Syntax"
        case .ruby: version.map { "Ruby \($0) Syntax Check" } ?? "Ruby Syntax Check"
        }
    }

    func diagnostic(_ issue: LocalEditorSyntaxTool.Issue, in text: String, lines: EditorLineIndex) -> EditorDiagnostic? {
        if let offset = issue.utf16Offset {
            guard (0...lines.length).contains(offset) else { return nil }
            let boundary = offset == lines.length ? offset : (text as NSString).rangeOfComposedCharacterSequence(at: offset).location
            guard let location = lines.location(at: boundary) else { return nil }
            return .init(offset: boundary, line: location.line, column: location.column, message: issue.message)
        }
        if self == .javaScript {
            let parserLines = EditorLineIndex(text.replacingOccurrences(of: "\u{2028}", with: "\n")
                .replacingOccurrences(of: "\u{2029}", with: "\n"))
            let offset: Int
            if issue.message == "Unexpected end of script" { offset = lines.length }
            else if let start = parserLines.start(ofLine: issue.line) { offset = start }
            else { return nil }
            guard let location = lines.location(at: offset) else { return nil }
            return .init(offset: offset, line: location.line, column: location.column, message: issue.message)
        }
        if self == .bash, issue.message == "syntax error: unexpected end of file",
           (lines.starts.count...lines.starts.count + 1).contains(issue.line), let end = lines.location(at: lines.length) {
            return .init(offset: lines.length, line: end.line, column: end.column, message: issue.message)
        }
        if self == .zsh, issue.line == lines.starts.count + 1, let end = lines.location(at: lines.length) {
            return .init(offset: lines.length, line: end.line, column: end.column, message: issue.message)
        }
        guard issue.line > 0, issue.column > 0, lines.starts.indices.contains(issue.line - 1) else { return nil }
        let source = text as NSString
        let start = lines.starts[issue.line - 1]
        let end = lines.starts.indices.contains(issue.line) ? lines.starts[issue.line] - 1 : source.length
        let line = source.substring(with: .init(location: start, length: end - start))
        let requested = issue.column - 1
        var column = 0, utf16 = 0
        for scalar in line.unicodeScalars {
            let width = self == .python ? 1 : scalar.utf8.count
            guard column + width <= requested else { break }
            column += width
            utf16 += scalar.utf16.count
        }
        return .init(offset: start + utf16, line: issue.line, column: utf16 + 1, message: issue.message)
    }

    func replacement(for fix: LocalEditorSyntaxTool.Issue.Fix, in text: String, lines: EditorLineIndex) -> EditorIndentationReplacement? {
        guard !text.utf8.contains(13), !text.utf8.contains(0), let start = lines.start(ofLine: fix.line) else { return nil }
        let end = lines.start(ofLine: fix.line + 1).map { $0 - 1 } ?? lines.length
        let line = (text as NSString).substring(with: .init(location: start, length: end - start)).utf8
        func utf16Offset(at column: Int) -> Int? {
            let bytes = column - 1
            guard bytes >= 0, bytes <= line.count, let prefix = String(bytes: line.prefix(bytes), encoding: .utf8) else { return nil }
            return start + prefix.utf16.count
        }
        guard let lower = utf16Offset(at: fix.startColumn), let upper = utf16Offset(at: fix.endColumn), upper >= lower else { return nil }
        let range = NSRange(location: lower, length: upper - lower)
        guard let swiftRange = Range(range, in: text),
              !text[swiftRange].unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !text[swiftRange].utf8.elementsEqual(fix.replacement.utf8) else { return nil }
        return .init(range: range, text: fix.replacement, selection: .init(location: lower, length: fix.replacement.utf16.count))
    }
}

struct EditorToolchainFormatSelection {
    let lines: NSRange
    let bytes: Range<Int>

    init?(_ selection: NSRange, in draft: String) {
        let index = EditorLineIndex(draft)
        guard selection.length > 0, (0...index.length).contains(selection.location),
              selection.length <= index.length - selection.location,
              let first = index.location(at: selection.location).flatMap({ index.contentRange(at: $0.line - 1) }),
              let last = index.location(at: NSMaxRange(selection) - 1).flatMap({ index.contentRange(at: $0.line - 1) })
        else { return nil }
        let range = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
        guard range.length > 0, let swiftRange = Range(range, in: draft) else { return nil }
        let prefix = draft[..<swiftRange.lowerBound].utf8.count
        lines = range
        bytes = prefix..<(prefix + draft[swiftRange].utf8.count)
    }

    func replacement(in formatted: String, originalLength: Int) -> EditorIndentationReplacement? {
        let source = formatted as NSString
        let length = source.length - (originalLength - lines.length)
        guard length >= 0 else { return nil }
        let selection = NSRange(location: lines.location, length: length)
        guard Range(selection, in: formatted) != nil else { return nil }
        return .init(range: lines, text: source.substring(with: selection), selection: selection)
    }
}
