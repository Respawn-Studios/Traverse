import AppKit
#if canImport(FileOperations)
import FileOperations
#endif

enum EditorCommandNotice: Sendable {
    case cannotFormatJSON, noJSONBlock, noMatchingBracket, noEnclosingBrackets, noCompleteConflict, noXMLClosingTag
    case indentationLiteralContext
    case noOtherCodeNames, tooManyCodeNames, selectedCodeNames(Int, scope: String)
    case noMarkdownFormat(EditorMarkdownFormat)
    case noMarkdownLink
    case markdownHeadingLink(EditorMarkdownPreview.HeadingLink.Unavailability)
    case invalidHTMLLink
    case noMarkdownBlockStyle
    case noMarkdownCodeBlock
    case noMarkdownTask
    case noMarkdownTable(EditorMarkdownTableAction)
    case noJSONPunctuationRepair(LocalJSONCheck.PunctuationRepair.Kind)
    case noJSONItemMove(LocalJSONCheck.SiblingMoveUnavailability)
    case noJSONObjectSort(LocalJSONCheck.ObjectSortUnavailability)
    case jsonIssue(EditorDiagnostic)
    var message: String {
        switch self {
        case .cannotFormatJSON: "Check the JSON syntax, or use Indent JSON as Written to keep incomplete text."
        case .indentationLiteralContext: "Traverse couldn’t check the draft’s string boundaries. Indentation stays as written."
        case .noJSONPunctuationRepair(.insert): "Traverse could not verify a single missing delimiter. The draft is unchanged."
        case .noJSONPunctuationRepair(.removeTrailingComma):
            "Traverse could not verify this comma removal. The draft is unchanged."
        case .noJSONItemMove(.noItem): "Place the caret inside a JSON property or array item."
        case .noJSONItemMove(.edge): "There is no neighboring item in that direction."
        case .noJSONItemMove(.attachedComment): "Review the comments around these items before moving them."
        case .noJSONItemMove(.invalidDocument): "Check the JSON syntax before moving an item."
        case .noJSONItemMove(.limit): "This draft exceeds the JSON item move limit."
        case .noJSONObjectSort(.noObject): "Place the caret inside a JSON object."
        case .noJSONObjectSort(.alreadyOrdered): "These JSON object keys are already in order."
        case .noJSONObjectSort(.attachedComment): "Review comments between these properties before sorting the object."
        case .noJSONObjectSort(.invalidDocument): "Check the JSON syntax before sorting the object."
        case .noJSONObjectSort(.limit): "This draft exceeds the JSON object sort limit."
        case .noJSONBlock: "Place the caret inside a complete JSON object or array."
        case .jsonIssue(let issue): "Line \(issue.line), column \(issue.column). \(issue.message)"
        case .noMatchingBracket: "Place the caret beside a matched code bracket."
        case .noEnclosingBrackets: "No enclosing bracket pair is available for this selection."
        case .noOtherCodeNames: "No other name with this spelling was found in the current function."
        case .tooManyCodeNames: "More than \(EditorCodeNameSearch.maximumSelectedMatches) names match in this function. Use Find to review them."
        case .selectedCodeNames(let count, let scope): "Selected \(count.formatted()) matching names in \(scope)."
        case .noCompleteConflict: "Place the caret inside a complete conflict marker block."
        case .noXMLClosingTag: "Traverse could not verify a missing XML end tag. The draft is unchanged."
        case .noMarkdownFormat(.inlineCode): "Select text on one Markdown line outside existing code. Inline Code supports drafts up to 128 KiB."
        case .noMarkdownFormat: "Select plain text on one Markdown line, or select a whole formatted span to remove its style. Formatting supports drafts up to 128 KiB."
        case .noMarkdownLink: "Select text on one Markdown line outside existing links or code, in a draft up to 128 KiB."
        case .markdownHeadingLink(.noLink): "Place the caret inside a Markdown link to a heading in this draft."
        case .markdownHeadingLink(.noHeading): "No matching heading was found in this draft."
        case .markdownHeadingLink(.partialDraft): "Traverse couldn’t check the complete Markdown draft for this heading."
        case .invalidHTMLLink: "Enter a web address, an email link or a relative path."
        case .noMarkdownBlockStyle: "Use Text Style on a standalone Markdown paragraph, heading, list item or quote in a draft up to 128 KiB."
        case .noMarkdownCodeBlock: "Place the caret on a blank line or select complete Markdown blocks. Code Block supports drafts up to 128 KiB."
        case .noMarkdownTask: "Place the caret on a Markdown checklist item in a draft up to 128 KiB."
        case .noMarkdownTable(.insert): "Place the caret on a blank line outside lists and code blocks. Tables support drafts up to 128 KiB."
        case .noMarkdownTable(.convertSelection): "Select complete tab-separated lines with matching column counts in a Markdown draft up to 128 KiB."
        case .noMarkdownTable(.insertRowBelow): "Place the caret on a row in a top-level Markdown table to insert a row below it."
        case .noMarkdownTable: "Place the caret inside a cell in a top-level Markdown table. Tables support drafts up to 128 KiB."
        }
    }
}

@MainActor enum EditorSelectionAdjustment: Int, CaseIterable {
    case expand, shrink

    static func menuItems(target: AnyObject, action: Selector) -> [NSMenuItem] {
        allCases.map { choice in
            let next = choice == .expand
            let item = BrowserMenus.item(next ? "Expand Selection" : "Shrink Selection", action,
                key: next ? "\u{f703}" : "\u{f702}", modifiers: [.command, .control, .shift], target: target)
            item.tag = choice.rawValue
            return item
        }
    }
}

/// One explicit in-memory edit; no URL, file access, Save or durable history.
private enum EditorPreparedLineCommand: Sendable {
    case unchanged, cancelled
    case select(NSRange)
    case selectCodeNames([NSRange], origin: NSRange, scopeName: String)
    case replace(EditorIndentationReplacement, TextDocumentValue, diagnostics: [EditorDiagnostic])
    case diagnostics([EditorDiagnostic])
    case refused(TextDocumentFailure)
    case notice(EditorCommandNotice)

    static func make(_ command: EditorLineCommand, text: String, selection: NSRange,
                     format: TextDocumentFormat, structure: EditorSelectionStructure?,
                     codeNames: EditorCodeNameSearch.ScopeSelection?) -> Self {
        guard !Task.isCancelled else { return .cancelled }
        let plan = EditorLineCommands.plan(command, text: text, selection: selection,
                                           maximumBytes: TextDocumentValue.maximumBytes, structure: structure, codeNames: codeNames)
        guard !Task.isCancelled else { return .cancelled }
        func incompleteJSONIssues(_ text: String) -> [EditorDiagnostic]? {
            guard case .formatJSON(.asWritten, let allowsComments) = command,
                  case .checked(let issues, _) = try? LocalJSONCheck.check(text, allowsComments: allowsComments) else { return nil }
            return issues.map(EditorDiagnostic.init)
        }
        switch plan {
        case .unchanged: return incompleteJSONIssues(text).map(Self.diagnostics) ?? .unchanged
        case .select(let range): return .select(range)
        case .selectCodeNames(let ranges, let origin, let name): return .selectCodeNames(ranges, origin: origin, scopeName: name)
        case .refused(let reason):
            if case .jsonSyntaxIssue(let issue) = reason { return .notice(.jsonIssue(issue)) }
            if reason == .cannotFormatJSON { return .notice(.cannotFormatJSON) }
            if reason == .indentationLiteralContext { return .notice(.indentationLiteralContext) }
            if case .noJSONPunctuationRepair(let kind) = reason { return .notice(.noJSONPunctuationRepair(kind)) }
            if case .noJSONItemMove(let reason) = reason { return .notice(.noJSONItemMove(reason)) }
            if case .noJSONObjectSort(let reason) = reason { return .notice(.noJSONObjectSort(reason)) }
            if reason == .noJSONBlock { return .notice(.noJSONBlock) }
            if reason == .noMatchingBracket { return .notice(.noMatchingBracket) }
            if reason == .noEnclosingBrackets { return .notice(.noEnclosingBrackets) }
            if reason == .noOtherCodeNames { return .notice(.noOtherCodeNames) }
            if reason == .tooManyCodeNames { return .notice(.tooManyCodeNames) }
            if reason == .noCompleteConflict { return .notice(.noCompleteConflict) }
            if reason == .noXMLClosingTag { return .notice(.noXMLClosingTag) }
            if case .noMarkdownFormat(let format) = reason { return .notice(.noMarkdownFormat(format)) }
            if reason == .noMarkdownLink { return .notice(.noMarkdownLink) }
            if case .markdownHeadingLink(let reason) = reason { return .notice(.markdownHeadingLink(reason)) }
            if reason == .invalidHTMLLink { return .notice(.invalidHTMLLink) }
            if reason == .noMarkdownBlockStyle { return .notice(.noMarkdownBlockStyle) }
            if reason == .noMarkdownCodeBlock { return .notice(.noMarkdownCodeBlock) }
            if reason == .noMarkdownTask { return .notice(.noMarkdownTask) }
            if case .noMarkdownTable(let action) = reason { return .notice(.noMarkdownTable(action)) }
            return .refused(reason == .tooLarge ? .tooLarge : .invalidReceipt)
        case .replace(let edit):
            let expected = (text as NSString).replacingCharacters(in: edit.range, with: edit.text)
            do {
                let value = try TextDocumentValue.edited(expected, format: format)
                guard value.text.utf16.elementsEqual(expected.utf16) else { return .refused(.invalidReceipt) }
                let diagnostics = incompleteJSONIssues(value.text) ?? []
                return Task.isCancelled ? .cancelled : .replace(edit, value, diagnostics: diagnostics)
            } catch let reason as TextDocumentFailure { return .refused(reason) }
            catch { return .refused(.invalidReceipt) }
        }
    }
}

/// One preparation and at most eight explicit repeated commands. Each queued
/// command takes a fresh snapshot; stale input clears the queue rather than
/// replaying commands against another document or text control.
@MainActor
final class EditorLineCommandController {
    private weak var surface: NativeTextEditorSurface?
    private var worker: Task<EditorPreparedLineCommand, Never>?
    private var delivery: Task<Void, Never>?
    private var request: UUID?
    private var pending: [EditorLineCommand] = []
    private var inputEpoch = UUID()
    private var admittedSelection: NSRange?
    private var expansionTrail: [EditorNavigationPosition] = []
    private var expandedSelection: NSRange?
    private var applying = false
    private var closed = false
    var onNotice: ((EditorCommandNotice) -> Void)?

    #if DEBUG
    /// Qualification only: task-boundary observations and one async hold. Neither
    /// hook can replace a plan, text, selection, native admission or its result.
    enum VerificationEvent: Sendable {
        case preparationStarted, preparationFinished, deliveryStarted, deliveryFinished
    }
    struct VerificationState: Sendable {
        let hasWorker: Bool, hasDelivery: Bool, pendingCount: Int, isClosed: Bool
        var hasRetainedWork: Bool { hasWorker || hasDelivery || pendingCount != 0 }
    }
    var eventForVerification: (@Sendable (VerificationEvent) -> Void)?
    var preparationHoldForVerification: (@Sendable () async -> Void)?
    var stateForVerification: VerificationState {
        .init(hasWorker: worker != nil, hasDelivery: delivery != nil,
              pendingCount: pending.count, isClosed: closed)
    }
    #endif

    init(surface: NativeTextEditorSurface) { self.surface = surface }

    var canNavigate: Bool {
        guard !closed, let surface, let window = surface.window,
              window.isKeyWindow, window.isVisible, window.attachedSheet == nil,
              window.firstResponder === surface.textView,
              !surface.textView.hasMarkedText(), surface.textView.selectedRanges.count == 1 else { return false }
        return true
    }

    var canPerform: Bool { canNavigate && surface?.textView.isEditable == true }
    var canPrepareFormatForSave: Bool { canPerform && worker == nil && pending.isEmpty }

    func canAdjustSelection(_ direction: EditorSelectionAdjustment) -> Bool {
        guard canNavigate, let surface, let lines = surface.lineIndex, lines.length > 0 else { return false }
        if direction == .expand { return surface.textView.selectedRange().length < lines.length }
        return worker == nil && !expansionTrail.isEmpty && expandedSelection == surface.textView.selectedRange()
    }

    func adjustSelection(_ direction: EditorSelectionAdjustment) {
        guard canAdjustSelection(direction), let surface else { return }
        if direction == .expand { perform(.expandSelection); return }
        guard let prior = expansionTrail.popLast() else { return }
        applying = true
        defer { applying = false }
        surface.restoreNavigationPosition(prior)
        expandedSelection = expansionTrail.isEmpty ? nil : prior.selection
    }

    private func forgetExpansion() {
        expandedSelection = nil
        expansionTrail.removeAll(keepingCapacity: true)
    }

    var canSelectCodeNames: Bool { canPerform && surface?.codeNamesInScope() != nil }
    var canFollowMarkdownHeading: Bool {
        canNavigate && surface?.textView.indentationLanguage == .markdown && surface?.textView.selectedRange().length == 0
    }

    private func admits(_ command: EditorLineCommand) -> Bool {
        if command == .selectCodeNamesInScope { return canSelectCodeNames }
        if command == .followMarkdownHeading { return canFollowMarkdownHeading }
        return command.changesText ? canPerform : canNavigate
    }

    func perform(_ command: EditorLineCommand) {
        guard admits(command) else { return }
        if worker != nil {
            guard pending.count < 8 else { NSSound.beep(); return }
            pending.append(command)
            return
        }
        begin(command)
    }

    func performCurrent(_ command: EditorLineCommand, generation: UUID) {
        guard worker == nil, pending.isEmpty, surface?.generation == generation, admits(command) else { return }
        begin(command)
    }

    func applyComparedChange(_ change: EditorComparisonApplication, completion: @escaping (Bool) -> Void) {
        guard worker == nil, pending.isEmpty, surface?.generation == change.editor.generation, canPerform else {
            completion(false); return
        }
        begin(.applyComparedChange(change), completion: completion)
    }

    func prepareJSONForSave(allowsComments: Bool, completion: @escaping (Bool) -> Void) {
        guard canPrepareFormatForSave, let surface else { completion(false); return }
        begin(.formatJSON(.indented(surface.indentationPreferences), allowsComments: allowsComments),
            acceptsUnchanged: true, completion: completion)
    }

    private func startNext() {
        guard worker == nil, let next = pending.first else { return }
        guard admits(next) else { pending.removeAll(); return }
        begin(pending.removeFirst())
    }

    private func begin(_ command: EditorLineCommand, acceptsUnchanged: Bool = false,
                       completion: ((Bool) -> Void)? = nil) {
        guard worker == nil, admits(command), let surface else { completion?(false); return }
        let original = surface.textView.string
        let selection = surface.textView.selectedRange()
        let generation = surface.generation
        let format = surface.documentFormat
        let structure = command == .expandSelection ? surface.selectionStructure() : nil
        let codeNames = command == .selectCodeNamesInScope ? surface.codeNamesInScope() : nil
        let id = UUID(), epoch = inputEpoch
        request = id; admittedSelection = selection
        #if DEBUG
        let verificationEvent = eventForVerification
        let verificationHold = preparationHoldForVerification
        #endif
        let task = Task.detached(priority: .userInitiated) {
            #if DEBUG
            verificationEvent?(.preparationStarted)
            defer { verificationEvent?(.preparationFinished) }
            await verificationHold?()
            #endif
            return EditorPreparedLineCommand.make(command, text: original, selection: selection, format: format,
                structure: structure, codeNames: codeNames)
        }
        worker = task
        delivery = Task { [weak self] in
            var applied = false
            defer { completion?(applied) }
            #if DEBUG
            verificationEvent?(.deliveryStarted)
            defer { verificationEvent?(.deliveryFinished) }
            #endif
            let prepared = await task.value
            guard let self, self.request == id else { return }
            self.request = nil; self.worker = nil; self.delivery = nil; self.admittedSelection = nil
            defer { self.startNext() }
            guard self.inputEpoch == epoch else { return }
            guard self.admits(command), let current = self.surface,
                  current.generation == generation,
                  current.documentFormat == format,
                  current.textView.selectedRange() == selection,
                  current.textView.string.utf16.elementsEqual(original.utf16) else { self.pending.removeAll(); return }
            self.applying = true
            defer { self.applying = false }
            switch prepared {
            case .cancelled: self.pending.removeAll(); return
            case .unchanged: applied = acceptsUnchanged
            case .refused(let reason): self.pending.removeAll(); current.onRejectedEdit?(reason)
            case .notice(.jsonIssue(let issue)):
                self.pending.removeAll()
                self.presentDiagnostics([issue], in: current)
            case .notice(let notice): self.pending.removeAll(); self.onNotice?(notice)
            case .diagnostics(let issues):
                self.presentDiagnostics(issues, in: current)
            case .selectCodeNames(let ranges, let origin, let scopeName):
                self.forgetExpansion()
                if let count = current.setOccurrenceSelection(ranges, showing: origin, allowsMore: false) {
                    applied = true
                    self.onNotice?(.selectedCodeNames(count, scope: scopeName))
                }
            case .select(let range):
                if command == .expandSelection, let position = current.navigationPosition() {
                    current.revealNavigationSelection(range, remembersLocation: false)
                    guard current.textView.selectedRange() == range else { self.forgetExpansion(); return }
                    if self.expansionTrail.count == 24 { self.expansionTrail.removeFirst() }
                    self.expansionTrail.append(position)
                    self.expandedSelection = range
                } else {
                    self.forgetExpansion()
                    current.revealNavigationSelection(range, remembersLocation: !command.changesText)
                }
            case .replace(let edit, let value, let diagnostics):
                guard command.changesText else { return }
                self.forgetExpansion()
                let name: String
                switch command {
                case .duplicateSelectedLines: name = "Duplicate Lines"
                case .duplicateSelectedLinesUp: name = "Duplicate Lines Up"
                case .insertLineBelow: name = "Insert Line Below"
                case .insertLineAbove: name = "Insert Line Above"
                case .moveLinesUp: name = "Move Lines Up"
                case .moveLinesDown: name = "Move Lines Down"
                case .toggleLineComment: name = "Toggle Line Comment"
                case .formatJSON(let style, _):
                    switch style {
                    case .compact: name = "Compact JSON"
                    case .asWritten: name = "Indent JSON as Written"
                    case .indented: name = "Format JSON"
                    case .enclosingBlock: name = "Format JSON Block"
                    case .repairAndIndent: name = "Fix and Format JSON"
                    }
                case .compactJSONRecords: name = "Compact JSON Records"
                case .repairJSONPunctuation(let repair, _):
                    name = repair.kind == .removeTrailingComma ? "Remove Trailing Comma" : "Repair Missing JSON Delimiter"
                case .insertXMLClosingTag: name = "Insert Missing XML End Tag"
                case .moveJSONItem(let direction, _): name = direction == .earlier ? "Move JSON Item Up" : "Move JSON Item Down"
                case .sortJSONObjectProperties: name = "Sort JSON Object Keys"
                case .sortSelectedLines(let descending): name = descending ? "Sort Lines Descending" : "Sort Lines Ascending"
                case .removeDuplicateLines: name = "Remove Duplicate Lines"
                case .deleteSelectedLines: name = "Delete Lines"
                case .joinSelectedLines: name = "Join Lines"
                case .reverseSelectedLines: name = "Reverse Selected Lines"
                case .transformCase(let style): name = "Transform to \(style.title)"
                case .trimTrailingWhitespace: name = "Trim Trailing Whitespace"
                case .convertIndentation(let conversion, _, _): name = conversion.title
                case .surroundSelection: name = "Surround Selection"
                case .insertHTMLElement(let tag): name = "Insert HTML \(tag.title)"
                case .htmlLink: name = "Insert HTML Link"
                case .markdownFormat(let format): name = format.title
                case .markdownLink: name = "Insert Markdown Link"
                case .markdownBlockStyle(let style): name = style.title
                case .toggleMarkdownTask: name = "Toggle Checklist Item"
                case .markdownTable(let action): name = action.title
                case .resolveConflict(let choice): name = choice.title
                case .applyComparedChange(let change):
                    name = switch change.kind {
                    case .selectedChange: "Apply Compared Change"
                    case .originalOnly: "Bring Original-Only Changes into Draft"
                    case .originalConflict: "Use Original Text in Conflict"
                    }
                case .insertSnippet: name = "Insert Code Snippet"
                case .insertPythonDocstring: name = "Insert Python Docstring"
                case .navigateBrackets, .expandSelection, .selectCodeNamesInScope, .followMarkdownHeading: return
                }
                applied = current.applyTextReplacement(edit, expecting: value, action: name)
                if applied { self.presentDiagnostics(diagnostics, in: current) }
                if !applied { self.pending.removeAll() }
            }
        }
    }

    private func presentDiagnostics(_ issues: [EditorDiagnostic], in surface: NativeTextEditorSurface) {
        guard let first = issues.first else { return }
        surface.presentDiagnostics(issues, for: surface.generation)
        onNotice?(.jsonIssue(first))
    }

    /// Synchronous input-boundary invalidation. Retain the cancelled worker
    /// until its actual delivery so a returning user cannot start a second one.
    func inputDidChange(preservingExpansion: Bool = false) {
        guard !closed, !applying else { return }
        if !preservingExpansion { forgetExpansion() }
        inputEpoch = UUID(); pending.removeAll(); worker?.cancel()
    }

    func selectionDidChange() {
        guard !applying, let surface else { return }
        let selection = surface.textView.selectedRange()
        if let expandedSelection, selection != expandedSelection { forgetExpansion() }
        if let admittedSelection, selection != admittedSelection { inputDidChange() }
    }

    func close() {
        forgetExpansion()
        closed = true; inputEpoch = UUID(); pending.removeAll()
        worker?.cancel(); surface = nil; onNotice = nil
        // Completion still clears request/worker/delivery after actual drain.
    }
}
