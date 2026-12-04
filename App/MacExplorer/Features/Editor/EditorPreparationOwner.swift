import Dispatch
import Foundation
#if canImport(FileOperations)
import FileOperations
#endif

/// Detached copy correlation only; no document-state or filesystem authority.
struct TextCopyCapture: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let id: UUID
    let binding: TextDocumentBinding
    let surfaceGeneration: UUID
    let format: TextDocumentFormat
    init(id: UUID = UUID(), binding: TextDocumentBinding, surfaceGeneration: UUID, format: TextDocumentFormat) {
        self.id = id; self.binding = binding; self.surfaceGeneration = surfaceGeneration; self.format = format
    }
    var description: String { "<text copy capture>" }
    var debugDescription: String { description }
}

struct EditorPresentationRequest: Sendable {
    let ticket: TextEditTicket?
    let generation: UUID
    let text: String
    let format: TextDocumentFormat
    let language: TextSyntaxLanguage
    let detectsLanguage: Bool
    let baseline: EditorSavedTextBaseline?
    let options: EditorPresentationOptions
}

struct EditorPresentationOptions: Sendable {
    var jsonSchema: EditorJSONSchemaSnapshot?
    var documentPreview: EditorDocumentPreview.Format?
    var showsLiveSyntaxIssues = true
    var usesNotebookOutline = false
}

final class EditorJSONSchemaSnapshot: @unchecked Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let id = UUID()
    let text: String
    let fileName: String?
    private let lock = NSLock()
    private var prepared: LocalJSONCheck.SchemaPreparation?

    init(text: String, fileName: String? = nil) {
        self.text = text
        self.fileName = fileName.map { name in
            String(String.UnicodeScalarView(name.unicodeScalars.prefix(256).map {
                CharacterSet.controlCharacters.contains($0) ? " " : $0
            }))
        }.flatMap { $0.isEmpty ? nil : $0 }
    }

    func preparation(cancelled: @escaping () -> Bool = { Task.isCancelled }) throws -> LocalJSONCheck.SchemaPreparation {
        if cancelled() { throw CancellationError() }
        if let cached = lock.withLock({ prepared }) { return cached }
        let computed = try LocalJSONCheck.prepareSchema(text, cancelled: cancelled)
        if cancelled() { throw CancellationError() }
        return lock.withLock {
            if let cached = prepared { return cached }
            prepared = computed
            return computed
        }
    }

    var description: String { "<selected JSON schema>" }
    var debugDescription: String { description }
}

enum EditorPreparationInput: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case presentation(EditorPresentationRequest)
    case save(capture: TextSaveCapture, text: String)
    case copy(capture: TextCopyCapture, text: String)
    var description: String { "<editor preparation request>" }
    var debugDescription: String { description }

    static func presentation(ticket: TextEditTicket?, surfaceGeneration: UUID, text: String,
                             format: TextDocumentFormat, language: TextSyntaxLanguage,
                             detectsLanguage: Bool = false,
                             baseline: EditorSavedTextBaseline? = nil, options: EditorPresentationOptions = .init()) -> Self {
        .presentation(.init(ticket: ticket, generation: surfaceGeneration, text: text, format: format,
            language: language, detectsLanguage: detectsLanguage, baseline: baseline, options: options))
    }

    // Both explicit publication intents occupy the same immutable slot. The
    // existing name remains compatible with ordinary Save callers.
    var isSave: Bool { switch self { case .save, .copy: true; case .presentation: false } }
    var captureID: UUID? { switch self { case .save(let capture, _): capture.id; case .copy(let capture, _): capture.id; case .presentation: nil } }
    var text: String {
        switch self { case .presentation(let request): request.text; case .save(_, let text), .copy(_, let text): text }
    }
    var format: TextDocumentFormat {
        switch self { case .presentation(let request): request.format; case .save(let capture, _): capture.format; case .copy(let capture, _): capture.format }
    }
}

struct EditorPreparedPresentation: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let value: TextDocumentValue
    let syntax: TextSyntaxResult
    let lines: EditorLineIndex
    let detectedLanguage: TextSyntaxLanguage?
    let syntaxLanguage: TextSyntaxLanguage
    let outline: EditorDocumentOutline
    let bracketMatches: EditorDelimiterWalk.MatchIndex?
    let opaqueScriptTokens: [TextSyntaxToken]?
    let folds: EditorFoldIndex?
    let diagnostics: EditorDiagnostics?
    let schemaID: UUID?
    let documentPreview: (format: EditorDocumentPreview.Format, value: EditorDocumentPreview)?
    let taskComments: EditorTaskComments?
    let unsavedLines: EditorUnsavedLineChanges?
    let conflicts: EditorConflictMarkers
    var description: String { "<prepared editor presentation>" }
    var debugDescription: String { description }
}

enum EditorPreparationResult: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case presentation(EditorPreparedPresentation)
    case save(TextDocumentValue)
    case copy(TextDocumentValue)
    case invalid(TextDocumentFailure)
    case cancelled
    var description: String { "<editor preparation result>" }
    var debugDescription: String { description }
}

final class EditorPreparationCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    func cancel() { lock.withLock { stopped = true } }
    var isCancelled: Bool { lock.withLock { stopped } }
}

/// One real computation per open document, one immutable Save/copy and one replaceable
/// presentation request. Typing can supersede coloring, never Command-S.
/// No file, bookmark, journal, network, autosave or draft-persistence authority.
@MainActor
final class EditorPreparationOwner {
    typealias Compute = @Sendable (EditorPreparationInput, EditorPreparationCancellation) -> EditorPreparationResult
    typealias Completion = @MainActor (EditorPreparationInput, EditorPreparationResult) -> Void
    private struct Request: Sendable {
        let id = UUID()
        let input: EditorPreparationInput
        let cancellation = EditorPreparationCancellation()
    }
    private let queue = DispatchQueue(label: "local.traverse.editor-preparation", qos: .userInitiated)
    private let compute: Compute
    private var completion: Completion?
    private var active: Request?
    private var pendingSave: Request?
    private var pendingPresentation: Request?
    private var latestPresentation: UUID?
    private var closed = false
    private var drainers: [CheckedContinuation<Void, Never>] = []

    init(compute: @escaping Compute = EditorPreparationOwner.prepare,
         completion: @escaping Completion) {
        self.compute = compute; self.completion = completion
    }
    var activeCount: Int { active == nil ? 0 : 1 }
    var pendingCount: Int { (pendingSave == nil ? 0 : 1) + (pendingPresentation == nil ? 0 : 1) }
    var hasSave: Bool { pendingSave != nil || active?.input.isSave == true }
    var isDraining: Bool { active != nil || pendingCount != 0 }

    func submit(_ input: EditorPreparationInput) throws {
        guard !closed else { throw TextDocumentFailure.closed }
        if input.isSave, hasSave { throw TextDocumentFailure.saveInProgress }
        if !input.isSave {
            latestPresentation = UUID(); pendingPresentation = nil
            if active?.input.isSave == false { active?.cancellation.cancel() }
        }
        // Admission avoids retaining an unbounded paste. Full validation and
        // encoding/token/index construction run only on the actual worker.
        guard input.text.utf8.count <= TextDocumentValue.maximumBytes else {
            completion?(input, .invalid(.tooLarge)); return
        }
        let request = Request(input: input)
        if input.isSave {
            pendingSave = request
            if active?.input.isSave == false { active?.cancellation.cancel() }
        } else {
            latestPresentation = request.id
            pendingPresentation = request
            if active?.input.isSave == false { active?.cancellation.cancel() }
        }
        startIfPossible()
    }

    func stopSave(_ captureID: UUID) {
        if active?.input.captureID == captureID { active?.cancellation.cancel() }
        if let pending = pendingSave, pending.input.captureID == captureID {
            pendingSave = nil
            completion?(pending.input, .cancelled)
        }
        finishDrainersIfIdle()
    }

    /// Awaiting the real worker is mandatory. Cancelling a Task or dismissing a
    /// window does not prove that it released the immutable text it owns.
    func closeAndDrain() async {
        closed = true; latestPresentation = nil; pendingPresentation = nil
        active?.cancellation.cancel()
        if let pending = pendingSave {
            pendingSave = nil; completion?(pending.input, .cancelled)
        }
        if active != nil {
            await withCheckedContinuation { drainers.append($0) }
        }
        completion = nil
    }

    nonisolated static func prepare(_ input: EditorPreparationInput,
                                    _ cancellation: EditorPreparationCancellation) -> EditorPreparationResult {
        guard !cancellation.isCancelled else { return .cancelled }
        let value: TextDocumentValue
        do {
            switch input {
            case .presentation(let request) where request.ticket == nil:
                value = try .edited(input.text, format: input.format)
            default:
                value = try .editedForSave(input.text, format: input.format)
            }
        }
        catch let failure as TextDocumentFailure { return .invalid(failure) }
        catch { return .invalid(.invalidReceipt) }
        guard !cancellation.isCancelled else { return .cancelled }
        switch input {
        case .save: return .save(value)
        case .copy: return .copy(value)
        case .presentation(let request):
            let lines = EditorLineIndex(value.text)
            guard !cancellation.isCancelled else { return .cancelled }
            let detected = request.detectsLanguage && request.language == .plain
                ? TextSyntaxLanguage.detected(in: value.text, cancelled: { cancellation.isCancelled }) : nil
            guard !cancellation.isCancelled else { return .cancelled }
            let selectedLanguage = detected ?? request.language
            let syntax: TextSyntaxResult, preparedOutline: EditorDocumentOutline?
            let fencedCode: [Range<Int>]
            if selectedLanguage == .dockerfile || selectedLanguage == .makefile {
                (syntax, preparedOutline) = EditorBuildSyntax.prepare(value.text, language: selectedLanguage, lines: lines,
                                                                      cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .ninja {
                (syntax, preparedOutline) = EditorNinjaSyntax.prepare(value.text, lines: lines,
                    cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .windowsBatch {
                (syntax, preparedOutline) = EditorWindowsBatchSyntax.prepare(value.text, lines: lines,
                    cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .webAssembly {
                (syntax, preparedOutline) = EditorWebAssemblySyntax.prepare(value.text, lines: lines,
                    cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .wgsl {
                (syntax, preparedOutline) = EditorWGSLSyntax.prepare(value.text, lines: lines,
                    cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .tcl {
                (syntax, preparedOutline) = EditorTclSyntax.prepare(value.text, lines: lines,
                    cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .systemVerilog {
                (syntax, preparedOutline) = EditorSystemVerilogSyntax.prepare(value.text, lines: lines,
                    cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .vhdl {
                (syntax, preparedOutline) = EditorVHDLSyntax.prepare(value.text, lines: lines,
                    cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .pkl {
                (syntax, preparedOutline) = EditorPklSyntax.prepare(value.text, lines: lines,
                    cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .fortran {
                (syntax, preparedOutline) = EditorFortranSyntax.prepare(value.text, lines: lines,
                    cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .prisma {
                (syntax, preparedOutline) = EditorPrismaSyntax.prepare(value.text, lines: lines,
                    cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .markdown {
                (syntax, fencedCode) = EditorMarkdownSyntax.prepare(value.text, cancelled: { cancellation.isCancelled })
                preparedOutline = nil
            } else if selectedLanguage.isProseMarkup {
                (syntax, preparedOutline) = EditorProseMarkupSyntax.prepare(value.text, language: selectedLanguage, lines: lines,
                    cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .gettext {
                (syntax, preparedOutline) = EditorGettextSyntax.prepare(value.text, lines: lines, cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .sshConfig {
                (syntax, preparedOutline) = EditorSSHConfigSyntax.prepare(value.text, lines: lines, cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .gitConfig {
                (syntax, preparedOutline) = EditorGitConfigSyntax.prepare(value.text, lines: lines, cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if let format = EditorGoManifestSyntax.Format(selectedLanguage) {
                (syntax, preparedOutline) = EditorGoManifestSyntax.prepare(value.text, format: format, lines: lines,
                    cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .httpRequest || selectedLanguage == .hurl {
                (syntax, preparedOutline) = EditorHTTPRequestSyntax.prepare(value.text, lines: lines,
                    hurl: selectedLanguage == .hurl, cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .dotenv {
                (syntax, preparedOutline) = EditorDotEnvSyntax.prepare(value.text, lines: lines, cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .gherkin {
                (syntax, preparedOutline) = EditorGherkinSyntax.prepare(value.text, lines: lines, cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .nginx {
                (syntax, preparedOutline) = EditorNginxSyntax.prepare(value.text, lines: lines, cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .typst {
                (syntax, preparedOutline) = EditorTypstSyntax.prepare(value.text, lines: lines, cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .fish {
                (syntax, preparedOutline) = EditorFishSyntax.prepare(value.text, lines: lines, cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .cue {
                (syntax, preparedOutline) = EditorCUESyntax.prepare(value.text, lines: lines, cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .justfile {
                (syntax, preparedOutline) = EditorJustfileSyntax.prepare(value.text, lines: lines, cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if selectedLanguage == .kdl {
                (syntax, preparedOutline) = EditorKDLSyntax.prepare(value.text, lines: lines, cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else if let format = EditorContentLineSyntax.Format(selectedLanguage) {
                (syntax, preparedOutline) = EditorContentLineSyntax.prepare(value.text, format: format, lines: lines,
                    cancelled: { cancellation.isCancelled })
                fencedCode = []
            } else {
                syntax = TextSyntax.color(value, language: selectedLanguage, cancelled: { cancellation.isCancelled })
                preparedOutline = nil
                fencedCode = []
            }
            guard !cancellation.isCancelled else { return .cancelled }
            let supportsBracketNavigation = EditorBracketNavigation.supports(selectedLanguage)
            let usesScriptStructure = selectedLanguage == .javascript || selectedLanguage == .typescript
            let delimiters = supportsBracketNavigation || usesScriptStructure
                ? EditorDelimiterWalk.capture(in: value.text, syntax: syntax, language: selectedLanguage,
                    cancelled: { cancellation.isCancelled }) : nil
            let navigationDelimiters = supportsBracketNavigation ? delimiters : nil
            let requestedPreview = request.options.documentPreview.flatMap { $0.supports(selectedLanguage) ? $0 : nil }
            let markdown = selectedLanguage == .markdown ? EditorMarkdownPreview.preparePresentation(
                value.text, lines: lines, syntax: syntax, rendersPreview: requestedPreview == .markdown,
                cancelled: { cancellation.isCancelled }) : nil
            let html = selectedLanguage == .html ? EditorDocumentPreview.prepare(value.text, format: .html,
                cancelled: { cancellation.isCancelled }) : nil
            let htmlOutline = html.map { EditorHTMLPreview.outline(from: $0, text: value.text, lines: lines,
                syntax: syntax, cancelled: { cancellation.isCancelled }) }
            let notebook = selectedLanguage == .json && (request.options.usesNotebookOutline || requestedPreview == .notebook)
                ? EditorNotebookPreview.preparePresentation(value.text, lines: lines, rendersPreview: requestedPreview == .notebook,
                    cancelled: { cancellation.isCancelled }) : nil
            let outline = preparedOutline ?? markdown?.outline ?? htmlOutline ?? notebook?.outline ?? EditorDocumentOutline.prepare(text: value.text, syntax: syntax,
                language: selectedLanguage, lines: lines, preparedDelimiters: delimiters, cancelled: { cancellation.isCancelled })
            let folds = EditorFoldIndex(navigationDelimiters?.pairs ?? [], scopes: outline.scopes, fencedCode: fencedCode,
                lines: lines, text: value.text)
            let schema = selectedLanguage == .json || selectedLanguage == .jsonc ? request.options.jsonSchema : nil
            let checksSyntax = request.options.showsLiveSyntaxIssues
            let table: EditorDelimitedPreview.Prepared? = if let delimiter = EditorDocumentPreview.Format(selectedLanguage)?.delimiter,
                requestedPreview != nil || checksSyntax {
                EditorDelimitedPreview.prepare(value.text, delimiter: delimiter, checking: checksSyntax ? lines : nil,
                    cancelled: { cancellation.isCancelled })
            } else { nil }
            let diagnostics: EditorDiagnostics? = if cancellation.isCancelled || !checksSyntax { nil }
                else if let issue = outline.diagnostic { .init(issues: [issue]) }
                else if case .checked(let issues, let more) = table?.check {
                    .init(issues: Array(issues.prefix(24)), hasMore: more || issues.count > 24)
                }
                else { liveJSONIssues(in: value.text, language: selectedLanguage, schema: schema, cancellation: cancellation) }
            let marks = request.baseline.flatMap { baseline in
                try? EditorTextComparison.unsavedLines(from: baseline, to: value.text, index: lines, cancelled: { cancellation.isCancelled })
            }
            let conflicts = EditorConflictMarkers.scan(value.text, index: lines, cancelled: { cancellation.isCancelled })
            let documentPreview: (EditorDocumentPreview.Format, EditorDocumentPreview)? = requestedPreview.flatMap { format in
                let rendered: EditorDocumentPreview?
                if format == .markdown { rendered = markdown?.preview }
                else if format == .html { rendered = html }
                else if format == .notebook { rendered = notebook?.preview }
                else if format.delimiter != nil { rendered = table?.preview }
                else {
                    rendered = EditorDocumentPreview.prepare(value.text, format: format, outline: outline, syntax: syntax, encoding: value.format.encoding,
                        cancelled: { cancellation.isCancelled })
                }
                return rendered.map { (format, $0) }
            }
            let taskComments = EditorTaskComments.supports(selectedLanguage) ? EditorTaskComments.prepare(text: value.text,
                syntax: syntax, lines: lines, cancelled: { cancellation.isCancelled }) : nil
            return cancellation.isCancelled ? .cancelled : .presentation(.init(value: value, syntax: syntax,
                lines: lines, detectedLanguage: detected, syntaxLanguage: selectedLanguage,
                outline: outline, bracketMatches: navigationDelimiters?.matches,
                opaqueScriptTokens: delimiters?.opaqueScriptTokens,
                folds: folds.byLine.isEmpty ? nil : folds,
                diagnostics: diagnostics, schemaID: schema?.id, documentPreview: documentPreview,
                taskComments: taskComments, unsavedLines: marks, conflicts: conflicts))
        }
    }

    private nonisolated static func liveJSONIssues(in text: String, language: TextSyntaxLanguage, schema: EditorJSONSchemaSnapshot?,
                                                  cancellation: EditorPreparationCancellation) -> EditorDiagnostics? {
        guard language.isJSON || language == .json5, text.utf8.count <= 128 << 10,
              text.utf8.contains(where: { $0 != 9 && $0 != 10 && $0 != 13 && $0 != 32 }) else {
            return nil
        }
        let result: LocalJSONCheck.Result?
        if language == .json5 { result = try? LocalJSONCheck.checkJSON5(text, cancelled: { cancellation.isCancelled }) }
        else if language == .jsonLines { result = try? LocalJSONCheck.checkJSONLines(text) }
        else {
            let cancelled = { cancellation.isCancelled }
            let allowsComments = language == .jsonc
            let checked: LocalJSONCheck.Result?
            if let schema {
                checked = try? LocalJSONCheck.check(text, allowsComments: allowsComments,
                    preparedSchema: schema.preparation(cancelled: cancelled), cancelled: cancelled)
            } else { checked = try? LocalJSONCheck.check(text, allowsComments: allowsComments, cancelled: cancelled) }
            if case .unavailable = checked, schema != nil, !cancelled() {
                result = try? LocalJSONCheck.check(text, allowsComments: allowsComments, cancelled: cancelled)
            } else { result = checked }
        }
        guard case .checked(let issues, let more) = result else { return nil }
        return .init(issues: issues.map(EditorDiagnostic.init).sorted { $0.offset < $1.offset }, hasMore: more)
    }

    private func startIfPossible() {
        guard !closed, active == nil else { return }
        let request: Request
        if let save = pendingSave { pendingSave = nil; request = save }
        else if let presentation = pendingPresentation { pendingPresentation = nil; request = presentation }
        else { finishDrainersIfIdle(); return }
        active = request
        let compute = compute
        queue.async { [self] in
            let result = compute(request.input, request.cancellation)
            DispatchQueue.main.async { [self] in finish(request, result: result) }
        }
    }

    private func finish(_ request: Request, result: EditorPreparationResult) {
        precondition(active?.id == request.id)
        active = nil
        if request.input.isSave {
            completion?(request.input, request.cancellation.isCancelled ? .cancelled : checked(result, for: request.input))
        } else if !closed, latestPresentation == request.id, !request.cancellation.isCancelled {
            completion?(request.input, checked(result, for: request.input))
        }
        startIfPossible()
        finishDrainersIfIdle()
    }

    private func checked(_ result: EditorPreparationResult, for input: EditorPreparationInput) -> EditorPreparationResult {
        switch result {
        case .save(let value):
            guard case .save = input, value.format == input.format else { return .invalid(.invalidReceipt) }
            return result
        case .copy(let value):
            guard case .copy = input, value.format == input.format else { return .invalid(.invalidReceipt) }
            return result
        case .presentation(let prepared):
            guard case .presentation(let request) = input,
                  prepared.value.format == input.format, prepared.lines.matches(prepared.value.text),
                  prepared.syntaxLanguage == (prepared.detectedLanguage ?? request.language),
                  prepared.schemaID == (prepared.syntaxLanguage == .json || prepared.syntaxLanguage == .jsonc ? request.options.jsonSchema?.id : nil),
                  prepared.documentPreview.map({ preview in
                      request.options.documentPreview == preview.format && preview.format.supports(prepared.syntaxLanguage)
                  }) ?? true,
                  prepared.taskComments == nil || EditorTaskComments.supports(prepared.syntaxLanguage),
                  prepared.unsavedLines.map({ $0.baselineID == request.baseline?.id }) ?? true,
                  prepared.detectedLanguage == nil || request.detectsLanguage && request.language == .plain else { return .invalid(.invalidReceipt) }
            return result
        case .invalid, .cancelled: return result
        }
    }
    private func finishDrainersIfIdle() {
        guard active == nil, pendingCount == 0 else { return }
        let waiting = drainers; drainers = []
        for waiter in waiting { waiter.resume() }
    }
}
