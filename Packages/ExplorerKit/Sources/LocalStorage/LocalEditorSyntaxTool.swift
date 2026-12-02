import Darwin
import ExplorerCore
import Foundation
import JavaScriptCore
import os
import Security

/// An explicit syntax inquiry on one captured buffer, with no source path,
/// project directory or user environment.
@_spi(ApplicationOwnership) public enum LocalEditorSyntaxTool: CaseIterable, Sendable {
    case python, swift, bash, c, cpp, javaScript, ruby, objectiveC, objectiveCPP, zsh
    case javaScriptModule, typeScriptModule, javaScriptCommonJS, typeScriptCommonJS

    public var requiresSelectedNode: Bool {
        switch self {
        case .javaScriptModule, .typeScriptModule, .javaScriptCommonJS, .typeScriptCommonJS: true
        default: false
        }
    }

    public enum ClangStandard: String, Equatable, Sendable {
        case c11, c17, c23
        case cpp17 = "c++17", cpp20 = "c++20", cpp23 = "c++23"

        public var title: String { rawValue.uppercased() }
    }

    public enum PythonGrammar: Int, CaseIterable, Sendable {
        case python37 = 7, python38, python39, python310, python311, python312, python313, python314

        public var title: String { "Python 3.\(rawValue)" }
    }

    public enum SwiftLanguageMode: String, CaseIterable, Sendable {
        case swift5 = "5", swift6 = "6"

        public var title: String { "Swift \(rawValue)" }
    }

    public var clangStandards: [ClangStandard] {
        switch self {
        case .c, .objectiveC: [.c11, .c17, .c23]
        case .cpp, .objectiveCPP: [.cpp17, .cpp20, .cpp23]
        default: []
        }
    }

    public var defaultClangStandard: ClangStandard? {
        switch self {
        case .c, .objectiveC: .c17
        case .cpp, .objectiveCPP: .cpp20
        default: nil
        }
    }

    public static let maximumBytes = 256 << 10
    private static let maximumIssues = 16
    fileprivate static let running = OSAllocatedUnfairLock(initialState: false)

    public struct Issue: Equatable, Sendable {
        public struct Fix: Equatable, Sendable {
            public let line: Int
            /// Columns are one-based UTF-8 byte positions. The end is exclusive.
            public let startColumn: Int
            public let endColumn: Int
            public let replacement: String
        }

        public let line: Int
        public let column: Int
        public let message: String
        public let fix: Fix?
        public let utf16Offset: Int?

        fileprivate init(line: Int, column: Int, message: String, fix: Fix? = nil, utf16Offset: Int? = nil) {
            self.line = line
            self.column = column
            self.message = message
            self.fix = fix
            self.utf16Offset = utf16Offset
        }
    }

    public enum Report: Equatable, Sendable {
        case checked(issues: [Issue], version: String?, more: Bool)
        case unlocatedTypeScriptIssue(String)
        case unavailable, unsupportedPythonGrammar, unsupportedSwiftLanguageMode, busy, tooLarge, stopped, incomplete
    }

    public func check(_ text: String, clangStandard: ClangStandard? = nil, pythonGrammar: PythonGrammar? = nil,
                      swiftLanguageMode: SwiftLanguageMode? = nil, selectedNode: URL? = nil,
                      retaining lifetime: (any Sendable)? = nil) async -> Report {
        guard text.utf8.count <= Self.maximumBytes else { return .tooLarge }
        if let clangStandard, !clangStandards.contains(clangStandard) { return .unavailable }
        if pythonGrammar != nil, self != .python { return .unavailable }
        if swiftLanguageMode != nil, self != .swift { return .unavailable }
        guard (selectedNode != nil) == requiresSelectedNode else { return .unavailable }
        let control = ReadOnlyToolChildControl()
        let standard = clangStandard ?? defaultClangStandard
        let worker = Task.detached(priority: .utility) {
            withExtendedLifetime(lifetime) {
                run(text, clangStandard: standard, pythonGrammar: pythonGrammar, swiftLanguageMode: swiftLanguageMode,
                    selectedNode: selectedNode, control: control)
            }
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: {
            control.requestStop()
        }
    }

    private var paths: [(String, String)] {
        switch self {
        case .python:
            [ ("/Applications/Xcode.app/Contents/Developer", "/usr/bin/python3"),
              ("/Library/Developer/CommandLineTools", "/usr/bin/python3") ]
        case .swift:
            [ ("/Applications/Xcode.app/Contents/Developer", "/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend"),
              ("/Library/Developer/CommandLineTools", "/usr/bin/swift-frontend") ]
        case .bash:
            [("/bin", "/bash")]
        case .zsh:
            [("/bin", "/zsh")]
        case .c, .cpp, .objectiveC, .objectiveCPP:
            [ ("/Applications/Xcode.app/Contents/Developer", "/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"),
              ("/Library/Developer/CommandLineTools", "/usr/bin/clang") ]
        case .javaScript, .javaScriptModule, .typeScriptModule, .javaScriptCommonJS, .typeScriptCommonJS: []
        case .ruby: [("/usr/bin", "/ruby")]
        }
    }

    private var identifier: String? {
        switch self {
        case .python: "com.apple.python3"
        case .swift: "com.apple.swift-frontend"
        case .bash: "com.apple.bash"
        case .zsh: "com.apple.zsh"
        case .c, .cpp, .objectiveC, .objectiveCPP: "com.apple.clang"
        case .javaScript, .javaScriptModule, .typeScriptModule, .javaScriptCommonJS, .typeScriptCommonJS: nil
        case .ruby: "com.apple.ruby"
        }
    }

    private var usesClang: Bool {
        switch self {
        case .c, .cpp, .objectiveC, .objectiveCPP: true
        default: false
        }
    }

    private static func clangArguments(language: String, standard: ClangStandard, usesCXX: Bool, usesObjectiveC: Bool) -> [String] {
        var flags = ["-cc1", "-fsyntax-only", "-fno-diagnostics-use-presumed-location", "-ferror-limit", "16",
            "-fdiagnostics-parseable-fixits",
            "-fbracket-depth", "256", "-nostdsysteminc", "-nobuiltininc", "-ivfsoverlay", "/dev/fd/1", "-x", language,
            "-std=\(standard.rawValue)"]
        if usesCXX {
            flags += ["-ftemplate-depth=128", "-fconstexpr-depth=128", "-fconstexpr-steps=100000"]
        }
        if usesObjectiveC {
            flags += ["-fobjc-runtime=macosx-15.0.0", "-fobjc-arc", "-fblocks"]
        }
        return flags + ["-"]
    }

    private func arguments(clangStandard: ClangStandard?, pythonGrammar: PythonGrammar?, swiftLanguageMode: SwiftLanguageMode?) -> [String] {
        switch self {
        case .python: ["-I", "-S", "-B", "-c", Self.pythonReader] + (pythonGrammar.map { [String($0.rawValue)] } ?? [])
        case .swift: ["-parse"] + (swiftLanguageMode.map { ["-swift-version", $0.rawValue] } ?? []) + ["-"]
        // Noninteractive stdin and a clean environment disable startup
        // files. Noexec parses the commands without evaluating the draft.
        case .bash: ["--noprofile", "--norc", "-n", "-s"]
        case .zsh: ["-f", "-n", "/dev/fd/0"]
        case .c: Self.clangArguments(language: "c", standard: clangStandard ?? .c17, usesCXX: false, usesObjectiveC: false)
        case .cpp: Self.clangArguments(language: "c++", standard: clangStandard ?? .cpp20, usesCXX: true, usesObjectiveC: false)
        case .objectiveC: Self.clangArguments(language: "objective-c", standard: clangStandard ?? .c17, usesCXX: false, usesObjectiveC: true)
        case .objectiveCPP: Self.clangArguments(language: "objective-c++", standard: clangStandard ?? .cpp20, usesCXX: true, usesObjectiveC: true)
        case .javaScript: []
        case .javaScriptModule, .javaScriptCommonJS:
            ["--no-warnings", "--check", self == .javaScriptModule ? "--input-type=module" : "--input-type=commonjs", "-"]
        case .typeScriptModule, .typeScriptCommonJS:
            ["--no-warnings", "--experimental-vm-modules", "--input-type=module", "--eval", Self.typeScriptReader]
                + (self == .typeScriptCommonJS ? ["--", "commonjs"] : [])
        case .ruby: ["--disable-gems", "-W0", "-EUTF-8:UTF-8", "-e", Self.rubyReader]
        }
    }

    // The compiler's virtual file system exposes no headers or project
    // paths. The read-only descriptor carries a fixed overlay, never a path
    // supplied by the draft. A separate sandbox limits the compiler process.
    private static let clangOverlay = Data(#"{"version":0,"redirecting-with":"redirect-only","roots":[{"type":"directory","name":"/","contents":[]}]}"#.utf8)
    fileprivate static let syntaxSandbox = """
        (version 1)
        (allow default)
        (deny network*)
        (deny file-write* file-mount file-unmount)
        (deny mach-lookup iokit-open)
        (deny process-fork process-exec)
        (allow process-exec (literal (param "TRAVERSE_EDITOR_SYNTAX_TOOL")))
        (deny file-read* (subpath "/Users") (subpath "/Volumes") (subpath "/private/tmp") (subpath "/private/var") (subpath "/dev"))
        """
    private static let clangSandbox = syntaxSandbox + "\n" + """
        (allow file-read* (literal "/dev/fd/1"))
        """
    // Even with -f, zsh may source the global zshenv. Deny it before the
    // child starts, and use the fixed pipe path for parser line numbers.
    private static let zshSandbox = syntaxSandbox + "\n" + """
        (deny file-read* (subpath "/etc") (subpath "/private/etc"))
        (allow file-read* (literal "/dev/fd/0"))
        """
    private static let nodeSandbox = syntaxSandbox + "\n" + """
        (allow file-read* file-map-executable (literal (param "TRAVERSE_EDITOR_SYNTAX_TOOL")))
        """

    private func run(_ text: String, clangStandard: ClangStandard?, pythonGrammar: PythonGrammar?, swiftLanguageMode: SwiftLanguageMode?,
                     selectedNode: URL?, control: ReadOnlyToolChildControl) -> Report {
        let accepted = Self.running.withLock { busy in
            if busy { return false }
            busy = true
            return true
        }
        guard accepted else { return .busy }
        defer { Self.running.withLock { $0 = false } }
        guard !control.stopRequested else { return .stopped }
        if self == .javaScript { return Self.javaScriptReport(text, control: control) }
        if let selectedNode {
            guard let tool = DraftToolProcess(selectedNode: selectedNode) else { return .unavailable }
            let options = arguments(clangStandard: nil, pythonGrammar: nil, swiftLanguageMode: nil)
            if self == .typeScriptModule || self == .typeScriptCommonJS {
                return Self.typeScriptReport(text, tool: tool, options: options, control: control)
            }
            return Self.nodeJavaScriptReport(text, tool: tool, options: options, control: control)
        }
        let sandbox = if usesClang { Self.clangSandbox } else if self == .zsh { Self.zshSandbox }
            else if self == .swift { Self.syntaxSandbox } else { nil as String? }
        guard let identifier, let tool = DraftToolProcess(paths: paths, identifier: identifier) else { return .unavailable }
        guard !control.stopRequested else { return .stopped }
        let arguments = arguments(clangStandard: clangStandard, pythonGrammar: pythonGrammar, swiftLanguageMode: swiftLanguageMode)
        guard let reply = tool.run(arguments, input: Data(text.utf8), sandbox: sandbox, overlay: usesClang ? Self.clangOverlay : nil,
                                   outputLimit: 4_096, control: control)
        else { return .unavailable }
        guard !reply.stdoutTruncated, !reply.stderrTruncated else { return .incomplete }
        guard !reply.stopped else { return .stopped }
        guard reply.complete else { return .incomplete }
        switch self {
        case .python:
            if pythonGrammar != nil, reply.status == 0, reply.stdout == Data("grammar-unavailable".utf8) {
                return .unsupportedPythonGrammar
            }
            return Self.versionedReport(reply)
        case .ruby: return Self.versionedReport(reply)
        case .swift:
            if let swiftLanguageMode, reply.status != 0,
               String(decoding: reply.stderr, as: UTF8.self).split(whereSeparator: \.isNewline).first?
                .contains("invalid value '\(swiftLanguageMode.rawValue)' in '-swift-version") == true {
                return .unsupportedSwiftLanguageMode
            }
            return Self.compilerReport(reply, offersFix: false)
        case .c, .cpp, .objectiveC, .objectiveCPP: return Self.compilerReport(reply, offersFix: true)
        case .bash: return Self.bashReport(reply)
        case .zsh: return Self.zshReport(reply)
        case .javaScript, .javaScriptModule, .typeScriptModule, .javaScriptCommonJS, .typeScriptCommonJS: return .incomplete
        }
    }

    private static func nodeJavaScriptReport(_ text: String, tool: DraftToolProcess, options: [String],
                                             control: ReadOnlyToolChildControl) -> Report {
        // An invalid generated draft blocks on stdin until the signed child
        // is checked. Its fixed diagnostic establishes this tool's grammar and version.
        let probeText = "const traverseSyntaxProbe = ;\n"
        guard let probe = tool.run(options, input: Data(probeText.utf8), sandbox: Self.nodeSandbox,
                                   outputLimit: 1_024, control: control) else {
            return control.stopRequested ? .stopped : .unavailable
        }
        guard !control.stopRequested, !probe.stopped else { return .stopped }
        guard probe.complete, !probe.stdoutTruncated, !probe.stderrTruncated, probe.stdout.isEmpty, probe.status == 1,
              let stderr = String(data: probe.stderr, encoding: .utf8), let version = Self.nodeVersion(stderr),
              Self.nodeJavaScriptIssue(stderr, in: probeText)?.message == "Unexpected token ';'" else { return .unavailable }
        guard let result = tool.run(options, input: Data(text.utf8), sandbox: Self.nodeSandbox,
                                    outputLimit: 1_024, control: control) else {
            return control.stopRequested ? .stopped : .unavailable
        }
        guard !control.stopRequested, !result.stopped else { return .stopped }
        guard result.complete, !result.stdoutTruncated, !result.stderrTruncated, result.stdout.isEmpty else { return .incomplete }
        if result.status == 0 && result.stderr.isEmpty { return .checked(issues: [], version: version, more: false) }
        guard result.status == 1, let stderr = String(data: result.stderr, encoding: .utf8),
              Self.nodeVersion(stderr) == version, let issue = Self.nodeJavaScriptIssue(stderr, in: text) else { return .incomplete }
        return .checked(issues: [issue], version: version, more: false)
    }

    private static func nodeVersion(_ stderr: String) -> String? {
        guard let last = stderr.split(separator: "\n").last, last.hasPrefix("Node.js v") else { return nil }
        return node24Version(last.dropFirst("Node.js v".count))
    }

    private static func node24Version(_ version: Substring) -> String? {
        let pieces = version.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 3, pieces[0] == "24",
              pieces.allSatisfy({ (1...6).contains($0.utf8.count) && $0.utf8.allSatisfy { (48...57).contains($0) } })
        else { return nil }
        return String(version)
    }

    // The argument is a fixed program. Draft bytes arrive through stdin and
    // are used only to compile a module or function body. No function or
    // module is linked or called, including the CommonJS loader bindings.
    private static let typeScriptReader = #"""
        import { readFileSync } from 'node:fs';
        import { stripTypeScriptTypes } from 'node:module';
        import { compileFunction, SourceTextModule } from 'node:vm';
        const version = process.versions.node;
        function report(status, message) {
            process.stdout.write(JSON.stringify([version, status, message]));
        }
        if (version.startsWith('24.')) {
            const draft = readFileSync(0, 'utf8');
            try {
                const stripped = stripTypeScriptTypes(draft, { mode: 'strip' });
                if (process.argv[1] === 'commonjs') {
                    const body = stripped.replace(/^#![^\r\n\u2028\u2029]*/, line => ' '.repeat(line.length));
                    compileFunction(body, ['exports', 'require', 'module', '__filename', '__dirname']);
                } else {
                    new SourceTextModule(stripped);
                }
                report('checked', '');
            } catch (error) {
                if (error instanceof SyntaxError) {
                    const status = error.code === 'ERR_UNSUPPORTED_TYPESCRIPT_SYNTAX' ? 'unsupported' : 'invalid';
                    report(status, error.message.slice(0, 240));
                } else {
                    report('incomplete', '');
                }
            }
        }
        """#

    private static func typeScriptReport(_ text: String, tool: DraftToolProcess, options: [String],
                                         control: ReadOnlyToolChildControl) -> Report {
        guard let reply = tool.run(options, input: Data(text.utf8), sandbox: nodeSandbox,
                                   outputLimit: 2_048, control: control) else {
            return control.stopRequested ? .stopped : .unavailable
        }
        guard !control.stopRequested, !reply.stopped else { return .stopped }
        guard reply.complete, !reply.stdoutTruncated, !reply.stderrTruncated else { return .incomplete }
        guard reply.status == 0, reply.stderr.isEmpty,
              let fields = try? JSONDecoder().decode([String].self, from: reply.stdout), fields.count == 3,
              let version = node24Version(fields[0][...]) else { return .unavailable }
        switch fields[1] {
        case "checked" where fields[2].isEmpty:
            return .checked(issues: [], version: version, more: false)
        case "invalid", "unsupported":
            guard let message = diagnostic(fields[2][...]) else { return .incomplete }
            return .unlocatedTypeScriptIssue(message)
        default:
            return .incomplete
        }
    }

    private static func nodeJavaScriptIssue(_ stderr: String, in text: String) -> Issue? {
        let rows = stderr.split(separator: "\n", omittingEmptySubsequences: false)
        let prefix = "SyntaxError: "
        guard rows.count > 5, rows[0].hasPrefix("[stdin]:"), let line = Int(rows[0].dropFirst(8)), line > 0,
              rows[3].isEmpty, rows[4].hasPrefix(prefix), let message = diagnostic(rows[4].dropFirst(prefix.count))
        else { return nil }
        // V8 counts CRLF as one break and treats CR, LF and U+2028/U+2029
        // as line boundaries. Keep offsets in the editor's UTF-16 space.
        let units = Array(text.utf16)
        var currentLine = 1, start = 0, end = 0
        while end < units.count {
            let value = units[end]
            if value == 13 || value == 10 || value == 0x2028 || value == 0x2029 {
                if currentLine == line { break }
                end += value == 13 && end + 1 < units.count && units[end + 1] == 10 ? 2 : 1
                currentLine += 1
                start = end
            } else { end += 1 }
        }
        guard currentLine == line, units[start..<end].elementsEqual(rows[1].utf16) else { return nil }
        let caret = rows[2]
        if caret.isEmpty, message == "Unexpected end of input", end == units.count {
            return .init(line: line, column: end - start + 1, message: message, utf16Offset: end)
        }
        let indent = caret.prefix { $0 == " " || $0 == "\t" }.count
        let marks = caret.dropFirst(indent)
        guard !marks.isEmpty, marks.allSatisfy({ $0 == "^" }), indent <= end - start else { return nil }
        return .init(line: line, column: indent + 1, message: message, utf16Offset: start + indent)
    }

    private static func javaScriptReport(_ text: String, control: ReadOnlyToolChildControl) -> Report {
        guard let context = JSGlobalContextCreate(nil) else { return .unavailable }
        defer { JSGlobalContextRelease(context) }
        let units = Array(text.utf16)
        guard let source = units.withUnsafeBufferPointer({ JSStringCreateWithCharacters($0.baseAddress, $0.count) })
        else { return .incomplete }
        defer { JSStringRelease(source) }
        guard !control.stopRequested else { return .stopped }
        var problem: JSValueRef?
        // The framework parses classic scripts here. Provide no host objects
        // or URL and never evaluate the draft.
        let valid = JSCheckScriptSyntax(context, source, nil, 1, &problem)
        guard !control.stopRequested else { return .stopped }
        if valid { return .checked(issues: [], version: nil, more: false) }
        guard let problem, let error = JSValueToObject(context, problem, nil) else { return .incomplete }
        func property(_ name: String) -> JSValueRef? {
            guard let key = JSStringCreateWithUTF8CString(name) else { return nil }
            defer { JSStringRelease(key) }
            return JSObjectGetProperty(context, error, key, nil)
        }
        guard let number = property("line"), JSValueIsNumber(context, number),
              let line = Int(exactly: JSValueToNumber(context, number, nil)), line > 0,
              let value = property("message"), JSValueIsString(context, value),
              let reason = JSValueToStringCopy(context, value, nil) else { return .incomplete }
        defer { JSStringRelease(reason) }
        var buffer = [CChar](repeating: 0, count: 1_024)
        let count = buffer.count
        let copied = JSStringGetUTF8CString(reason, &buffer, count)
        let message = String(decoding: buffer.prefix(max(0, copied - 1)).map(UInt8.init(bitPattern:)), as: UTF8.self)
        guard let checked = diagnostic(message[...]) else { return .incomplete }
        return .checked(issues: [.init(line: line, column: 1, message: checked)], version: nil, more: false)
    }

    // The fixed script uses Python's compiler on a string and discards the
    // resulting code object. It never evaluates the draft or imports from it.
    private static let pythonReader = """
        import sys
        minor = int(sys.argv[1]) if len(sys.argv) == 2 else None
        draft = sys.stdin.buffer.read(262145)
        if len(draft) > 262144:
            sys.exit(2)
        if minor is not None and sys.version_info[:2] < (3, max(8, minor)):
            sys.stdout.buffer.write(b'grammar-unavailable')
            raise SystemExit(0)
        version = '.'.join(str(n) for n in sys.version_info[:3])
        try:
            source = draft.decode('utf-8')
            if minor is not None:
                import ast
                source = ast.parse(source, filename='<draft>', mode='exec', feature_version=(3, minor))
            compile(source, '<draft>', 'exec', dont_inherit=True)
        except SyntaxError as problem:
            line = max(1, problem.lineno or 1)
            column = max(1, problem.offset or 1)
            message = ' '.join(str(problem.msg).split())[:240]
            sys.stdout.buffer.write(f'{version}\\n{line}\\n{column}\\n{message}'.encode('utf-8'))
        else:
            sys.stdout.buffer.write(version.encode('ascii'))
        """

    // A fixed launcher compiles the captured string and discards the
    // instructions. The draft is never a script argument to the interpreter.
    private static let rubyReader = #"""
        draft = STDIN.read(262145)
        exit 2 if draft.bytesize > 262144
        begin
          RubyVM::InstructionSequence.compile(draft, '<draft>', '<draft>', 1)
        rescue SyntaxError => problem
          match = /\A<draft>:(\d+):\s*([^\r\n]+)/.match(problem.message)
          exit 2 if match.nil?
          message = match[2].encode('UTF-8', invalid: :replace, undef: :replace).slice(0, 240)
          STDOUT.write([RUBY_VERSION, match[1], '1', message].join("\n"))
        else
          STDOUT.write(RUBY_VERSION)
        end
        """#

    private static func versionedReport(_ reply: NativeToolPipes.Output) -> Report {
        guard reply.status == 0, let message = String(data: reply.stdout, encoding: .utf8) else { return .incomplete }
        let lines = message.split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false)
        guard let version = lines.first, version.split(separator: ".").count == 3,
              version.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }) else { return .incomplete }
        if lines.count == 1 { return .checked(issues: [], version: String(version), more: false) }
        guard lines.count == 4, let line = Int(lines[1]), let column = Int(lines[2]), line > 0, column > 0,
              let text = diagnostic(lines[3]) else { return .incomplete }
        return .checked(issues: [.init(line: line, column: column, message: text)], version: String(version), more: false)
    }

    private static func compilerReport(_ reply: NativeToolPipes.Output, offersFix: Bool) -> Report {
        guard [0, 1].contains(reply.status), let errors = String(data: reply.stderr, encoding: .utf8) else { return .incomplete }
        var issues: [Issue] = []
        var next = errors.contains("fatal error: too many errors emitted, stopping now")
        let collectFixes = offersFix && reply.status == 1
        var fixOwner: Int?
        var sawFix = false
        for row in errors.split(separator: "\n") {
            if row.hasPrefix("fix-it:") {
                guard let index = fixOwner else { continue }
                let issue = issues[index]
                let fix = sawFix ? nil : clangFix(row)
                issues[index] = .init(line: issue.line, column: issue.column, message: issue.message,
                                      fix: fix?.line == issue.line ? fix : nil)
                sawFix = true
                continue
            }
            // Source/caret excerpts are indented. A new diagnostic, including a
            // note or one from another file, ends the previous diagnostic block.
            if row.first?.isWhitespace == true { continue }
            fixOwner = nil
            sawFix = false
            guard row.hasPrefix("<stdin>:") else { continue }
            let fields = row.split(separator: ":", maxSplits: 4, omittingEmptySubsequences: false)
            guard fields.count == 5, let line = Int(fields[1]), let column = Int(fields[2]), line > 0, column > 0,
                  [" error", " warning", " fatal error"].contains(fields[3]), let message = diagnostic(fields[4]) else { continue }
            if issues.count == maximumIssues { next = true; break }
            if collectFixes { fixOwner = issues.count }
            issues.append(.init(line: line, column: column, message: message))
        }
        guard reply.status == 0 || !issues.isEmpty else { return .incomplete }
        if collectFixes, next {
            issues = issues.map { .init(line: $0.line, column: $0.column, message: $0.message) }
        }
        return .checked(issues: issues, version: nil, more: next)
    }

    private static func clangFix(_ row: Substring) -> Issue.Fix? {
        // Offer only one short, unescaped edit within the draft's physical line.
        // Other diagnostics still retain their normal navigation.
        guard row.utf8.count <= 160,
              let match = row.wholeMatch(of: #/fix-it:"<stdin>":\{([0-9]{1,6}):([0-9]{1,6})-([0-9]{1,6}):([0-9]{1,6})\}:"([^"\\]*)"/#),
              let line = Int(match.1), line > 0, let start = Int(match.2), start > 0,
              Int(match.3) == line, let end = Int(match.4), end >= start, end - start <= 64,
              match.5.utf8.count <= 64, match.5.utf8.allSatisfy({ (32...126).contains($0) }),
              end > start || !match.5.isEmpty else { return nil }
        return .init(line: line, startColumn: start, endColumn: end, replacement: String(match.5))
    }

    private static func bashReport(_ reply: NativeToolPipes.Output) -> Report {
        guard reply.stdout.isEmpty else { return .incomplete }
        if reply.status == 0, reply.stderr.isEmpty { return .checked(issues: [], version: nil, more: false) }
        guard reply.status == 2, let errors = String(data: reply.stderr, encoding: .utf8) else { return .incomplete }
        let prefix = "/bin/bash: line "
        var issues: [Issue] = []
        for row in errors.split(separator: "\n") where row.hasPrefix(prefix) {
            let fields = row.dropFirst(prefix.count).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            // Skip the separate source echo, which Bash encloses in quotes.
            guard fields.count == 2, let line = Int(fields[0]), line > 0,
                  let message = diagnostic(fields[1]),
                  message.hasPrefix("syntax error") || message.hasPrefix("unexpected EOF while looking for matching ") else { continue }
            if issues.count == maximumIssues { return .checked(issues: issues, version: nil, more: true) }
            issues.append(.init(line: line, column: 1, message: message))
        }
        return issues.isEmpty ? .incomplete : .checked(issues: issues, version: nil, more: false)
    }

    private static func zshReport(_ reply: NativeToolPipes.Output) -> Report {
        guard reply.stdout.isEmpty else { return .incomplete }
        if reply.status == 0, reply.stderr.isEmpty { return .checked(issues: [], version: nil, more: false) }
        guard reply.status == 1, let errors = String(data: reply.stderr, encoding: .utf8) else { return .incomplete }
        let prefix = "/dev/fd/0:"
        var issues: [Issue] = []
        for row in errors.split(separator: "\n") where row.hasPrefix(prefix) {
            let fields = row.dropFirst(prefix.count).split(separator: ":", maxSplits: 1)
            guard fields.count == 2, let line = Int(fields[0]), line > 0, let message = diagnostic(fields[1]),
                  message.hasPrefix("parse error") || message.hasPrefix("unmatched ") else { continue }
            if issues.count == maximumIssues { return .checked(issues: issues, version: nil, more: true) }
            issues.append(.init(line: line, column: 1, message: message))
        }
        return issues.isEmpty ? .incomplete : .checked(issues: issues, version: nil, more: false)
    }

    private static func diagnostic(_ input: Substring) -> String? {
        let text = String(input.prefix(240)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return text
    }
}

/// An explicit stdin/stdout formatting request for one open draft.
@_spi(ApplicationOwnership) public enum LocalEditorDraftFormatter: Sendable {
    case swift, c, cpp, objectiveC, objectiveCPP

    public enum Report: Equatable, Sendable {
        case formatted(String), invalidSyntax, outsideSelection, unavailable, busy, tooLarge, stopped, incomplete
    }

    /// A selection is a nonempty range of UTF-8 byte offsets in the captured draft.
    public func format(_ draft: String, tabWidth: Int, insertingTabs: Bool, selection: Range<Int>? = nil) async -> Report {
        let byteCount = draft.utf8.count
        guard byteCount <= LocalEditorSyntaxTool.maximumBytes else { return .tooLarge }
        guard [2, 4, 8].contains(tabWidth) else { return .incomplete }
        if let selection, selection.isEmpty || selection.lowerBound < 0 || selection.upperBound > byteCount {
            return .incomplete
        }
        let control = ReadOnlyToolChildControl()
        let worker = Task.detached(priority: .utility) {
            run(Data(draft.utf8), tabWidth: tabWidth, insertingTabs: insertingTabs, selection: selection, control: control)
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { control.requestStop() }
    }

    private func run(_ draft: Data, tabWidth: Int, insertingTabs: Bool, selection: Range<Int>?,
                     control: ReadOnlyToolChildControl) -> Report {
        if let selection {
            func startsScalar(_ offset: Int) -> Bool { offset == draft.count || draft[offset] & 0b1100_0000 != 0b1000_0000 }
            guard startsScalar(selection.lowerBound), startsScalar(selection.upperBound) else { return .incomplete }
        }
        let gate = LocalEditorSyntaxTool.running
        guard gate.withLock({ busy in
            guard !busy else { return false }
            busy = true
            return true
        }) else { return .busy }
        defer { gate.withLock { $0 = false } }
        let name = self == .swift ? "swift-format" : "clang-format"
        let paths = [("/Applications/Xcode.app/Contents/Developer", "/Toolchains/XcodeDefault.xctoolchain/usr/bin/" + name),
                     ("/Library/Developer/CommandLineTools", "/usr/bin/" + name)]
        let sandbox = LocalEditorSyntaxTool.syntaxSandbox
        guard !control.stopRequested else { return .stopped }
        guard let tool = DraftToolProcess(paths: paths, identifier: "com.apple." + name) else { return .unavailable }
        var arguments: [String]
        if let suffix = clangFileSuffix {
            let tabStyle = insertingTabs ? "ForIndentation" : "Never"
            // Explicit inline style avoids filesystem configuration discovery.
            // Never sort imports or rewrite comments, strings, or braces.
            let style = """
                {BasedOnStyle: LLVM, UseTab: \(tabStyle), IndentWidth: \(tabWidth), TabWidth: \(tabWidth),
                 ObjCBlockIndentWidth: \(tabWidth), SortIncludes: Never, SortUsingDeclarations: Never,
                 BreakStringLiterals: false, ReflowComments: Never, FixNamespaceComments: false,
                 InsertBraces: false, RemoveBracesLLVM: false, ColumnLimit: 0, AllowShortFunctionsOnASingleLine: None}
                """
            arguments = ["--assume-filename=/TraverseDraft.\(suffix)", "--fallback-style=none",
                "--fail-on-incomplete-format", "--style=" + style]
            if let selection { arguments += ["--offset=\(selection.lowerBound)", "--length=\(selection.count)"] }
        } else {
            switch swiftArguments(tool, tabWidth: tabWidth, insertingTabs: insertingTabs, control: control) {
            case .success(let inline): arguments = ["format", "--configuration", inline, "--no-color-diagnostics"]
            case .failure(let issue): return issue.report
            }
            if let selection { arguments += ["--offsets", "\(selection.lowerBound):\(selection.upperBound)"] }
            arguments.append("-")
        }
        guard let result = tool.run(arguments, input: draft, sandbox: sandbox, outputLimit: 1 << 20, control: control)
        else { return control.stopRequested ? .stopped : .unavailable }
        guard !result.stopped else { return .stopped }
        guard result.complete, !result.stdoutTruncated, !result.stderrTruncated else { return .incomplete }
        let diagnostic = String(decoding: result.stderr, as: UTF8.self)
        if self == .swift, result.status == 1, diagnostic.hasPrefix("<stdin>:") || diagnostic.hasPrefix("/<stdin>:") {
            return .invalidSyntax
        }
        guard result.status == 0, result.stderr.isEmpty, let formatted = String(data: result.stdout, encoding: .utf8) else {
            return .incomplete
        }
        if self != .swift {
            func nonSpacing(_ byte: UInt8) -> Bool { byte != 9 && byte != 10 && byte != 13 && byte != 32 }
            guard draft.lazy.filter(nonSpacing).elementsEqual(result.stdout.lazy.filter(nonSpacing))
            else { return .incomplete }
        }
        if let selection {
            let prefix = draft.prefix(selection.lowerBound), suffix = draft.dropFirst(selection.upperBound)
            guard result.stdout.count >= prefix.count + suffix.count, result.stdout.starts(with: prefix),
                  result.stdout.suffix(suffix.count).elementsEqual(suffix) else { return .outsideSelection }
        }
        return .formatted(formatted)
    }

    private var clangFileSuffix: String? {
        switch self {
        case .swift: nil
        case .c: "c"
        case .cpp: "cpp"
        case .objectiveC: "m"
        case .objectiveCPP: "mm"
        }
    }

    private enum ConfigurationIssue: Error {
        case stopped, unavailable, incomplete
        var report: Report {
            switch self { case .stopped: .stopped; case .unavailable: .unavailable; case .incomplete: .incomplete }
        }
    }

    private func swiftArguments(_ tool: DraftToolProcess, tabWidth: Int, insertingTabs: Bool,
                                control: ReadOnlyToolChildControl) -> Result<String, ConfigurationIssue> {
        guard let baseline = tool.run(["dump-configuration"], input: Data(), sandbox: LocalEditorSyntaxTool.syntaxSandbox,
            outputLimit: 16 << 10, control: control)
        else { return .failure(control.stopRequested ? .stopped : .unavailable) }
        guard !baseline.stopped else { return .failure(.stopped) }
        guard baseline.complete, !baseline.stdoutTruncated, !baseline.stderrTruncated, baseline.status == 0,
              let defaults = (try? JSONSerialization.jsonObject(with: baseline.stdout)) as? [String: Any],
              let rules = defaults["rules"] as? [String: Bool], (1...128).contains(rules.count) else { return .failure(.incomplete) }
        // Turn off the installed tool's rewriting rules, including new ones.
        let configuration: [String: Any] = ["rules": rules.mapValues { _ in false },
            "indentation": insertingTabs ? ["tabs": 1] : ["spaces": tabWidth], "tabWidth": tabWidth]
        guard let bytes = try? JSONSerialization.data(withJSONObject: configuration, options: [.sortedKeys]),
              bytes.count <= 16 << 10, let inline = String(data: bytes, encoding: .utf8) else { return .failure(.incomplete) }
        return .success(inline)
    }
}

private struct DraftToolProcess {
    let executable: URL
    let requirement: SecRequirement
    private let selectedFile: SelectedFile?

    private struct SelectedFile {
        let observation: stat

        init?(_ descriptor: Int32) {
            var info = stat(), volume = statfs()
            guard fstat(descriptor, &info) == 0, fstatfs(descriptor, &volume) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 != 0, info.st_mode & 0o022 == 0,
                  info.st_uid == 0 || info.st_uid == geteuid(),
                  info.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0
            else { return nil }
            observation = info
        }

        func matches(_ info: stat) -> Bool {
            observation.st_dev == info.st_dev && observation.st_ino == info.st_ino && observation.st_size == info.st_size
                && observation.st_mode == info.st_mode && observation.st_flags == info.st_flags && observation.st_uid == info.st_uid
                && observation.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec && observation.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec
                && observation.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec && observation.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec
                && observation.st_birthtimespec.tv_sec == info.st_birthtimespec.tv_sec
                && observation.st_birthtimespec.tv_nsec == info.st_birthtimespec.tv_nsec
        }

        func matchesNamed(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path, &info) == 0 && matches(info)
        }
    }

    init?(paths: [(String, String)], identifier: String) {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString("anchor apple and identifier \"\(identifier)\"" as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return nil }
        for (root, relative) in paths {
            let url = URL(fileURLWithPath: root + relative).resolvingSymlinksInPath()
            guard url.path.hasPrefix(root + "/") else { continue }
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_uid == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o022 == 0 else { continue }
            var code: SecStaticCode?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                  SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else { continue }
            self.executable = url
            self.requirement = requirement
            self.selectedFile = nil
            return
        }
        return nil
    }

    init?(selectedNode: URL) {
        let observed: (URL, SecRequirement, SelectedFile)? = try? LocalFileSystem.withoutMaterializingDatalessFiles {
            guard selectedNode.isFileURL, selectedNode.host == nil || selectedNode.host == "" || selectedNode.host == "localhost",
                  !KnownCloudLocation.contains(selectedNode) else { throw LocalStorageError.unavailable }
            let url = selectedNode.resolvingSymlinksInPath()
            guard url.lastPathComponent == "node", !KnownCloudLocation.contains(url) else { throw LocalStorageError.unavailable }
            let fd = open(url.path, O_EVTONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard fd >= 0 else { throw LocalStorageError.unavailable }
            defer { close(fd) }
            guard let selected = SelectedFile(fd) else { throw LocalStorageError.unavailable }
            var code: SecStaticCode?, facts: CFDictionary?
            let flags = SecCSFlags(rawValue: kSecCSStrictValidate)
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                  SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess,
                  SecCodeCopySigningInformation(code, [], &facts) == errSecSuccess,
                  let digest = (facts as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
                  digest.count == 20 else { throw LocalStorageError.unavailable }
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString("cdhash H\"\(hex)\"" as CFString, [], &requirement) == errSecSuccess,
                  let requirement, SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess,
                  selected.matchesNamed(url) else { throw LocalStorageError.unavailable }
            return (url, requirement, selected)
        }
        guard let (url, requirement, selected) = observed else { return nil }
        self.executable = url
        self.requirement = requirement
        self.selectedFile = selected
    }

    private func hasSelectedExecutable() -> Bool {
        guard let selectedFile else { return true }
        return (try? LocalFileSystem.withoutMaterializingDatalessFiles {
            let descriptor = open(executable.path, O_EVTONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            var state = stat()
            return fstat(descriptor, &state) == 0 && selectedFile.matches(state) && selectedFile.matchesNamed(executable)
        }) == true
    }

    func run(_ arguments: [String], input bytes: Data, sandbox: String?, overlay: Data? = nil,
             outputLimit: Int, control: ReadOnlyToolChildControl) -> NativeToolPipes.Output? {
        guard !control.stopRequested, hasSelectedExecutable() else { return nil }
        let child = Process()
        let input = Pipe(), errors = Pipe()
        let output = overlay == nil ? Pipe() : nil, overlayPipe = overlay == nil ? nil : Pipe()
        if let overlay, let overlayPipe {
            do {
                try overlayPipe.fileHandleForWriting.write(contentsOf: overlay)
                try overlayPipe.fileHandleForWriting.close()
            } catch { return nil }
            child.standardOutput = overlayPipe.fileHandleForReading
        } else if let output { child.standardOutput = output }
        if let sandbox {
            child.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            child.arguments = ["-D", "TRAVERSE_EDITOR_SYNTAX_TOOL=\(executable.path)", "-p", sandbox, executable.path] + arguments
        } else {
            child.executableURL = executable
            child.arguments = arguments
        }
        child.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        child.environment = ["LANG": "C", "LC_ALL": "C"]
        child.standardInput = input
        child.standardError = errors
        do { try child.run() } catch { return nil }
        try? overlayPipe?.fileHandleForReading.close()
        control.attach(child)
        defer { control.detachAfterReap() }
        let attributes = [kSecGuestAttributePid: NSNumber(value: child.processIdentifier)] as CFDictionary
        var admitted = false
        let deadline = ProcessInfo.processInfo.systemUptime + (sandbox != nil ? 1 : 0)
        repeat {
            var code: SecCode?
            admitted = SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess
                && code.map { SecCodeCheckValidity($0, [], requirement) == errSecSuccess } == true
            // Wait for sandbox-exec to become the verified tool before sending bytes.
            guard !admitted, child.isRunning, !control.stopRequested, ProcessInfo.processInfo.systemUptime < deadline else { break }
            usleep(5_000)
        } while true
        let body: NativeToolPipes.Input?
        if admitted && !control.stopRequested && hasSelectedExecutable() { body = .init(pipe: input, bytes: bytes) }
        else {
            try? input.fileHandleForWriting.close()
            control.requestStop()
            body = nil
        }
        let reply = NativeToolPipes.collect(child, output: output, outputLimit: outputLimit, errors: errors, errorLimit: 32 << 10,
                                           query: .init(control: control, timeout: 5), input: body)
        return admitted ? reply : nil
    }
}
