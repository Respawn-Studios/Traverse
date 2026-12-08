import AppKit
@_spi(ApplicationOwnership) import CloudStorage
import GitStorage
import Combine
import ExplorerCore
@_spi(ApplicationOwnership) import LocalStorage
import UniformTypeIdentifiers
#if canImport(FileOperations)
@_spi(ApplicationOwnership) import FileOperations
#endif


@MainActor extension NativeTextEditorWindow {
    func readProjectConfiguration(for source: EditorFileComparisonSource, change: ProjectConfigurationChange,
        in parent: NSWindow, chooseFolder: @escaping @MainActor () async -> URL?) {
        guard let document = source.localURL else { return }
        let generation = surface.generation
        let draft = surface.textView.string, format = surface.documentFormat, selection = surface.textView.selectedRange()
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let self, let parent else { return }
            @MainActor func isCurrent() -> Bool {
                guard !Task.isCancelled, !closing, window === parent, parent.isVisible, parent.attachedSheet == nil,
                      parent.isKeyWindow || NSApp.keyWindow == nil, !documentWorking, surface.textView.isEditable,
                      !surface.textView.hasMarkedText(), surface.generation == generation,
                      let live = diskComparisonSource?() else { return false }
                if change == .whitespace {
                    guard surface.documentFormat == format, surface.textView.selectedRanges.count == 1,
                          surface.textView.selectedRange() == selection else { return false }
                }
                return live.reference == source.reference && live.draftBinding == source.draftBinding
            }
            guard let folder = await chooseFolder(), isCurrent() else { return }
            let worker = Task.detached(priority: .userInitiated) { () throws -> ProjectConfigurationPlan in
                switch change {
                case .indentation:
                    return .indentation(try LocalEditorConfigIndentation.read(in: folder, for: document))
                case .whitespace:
                    let rules = try LocalEditorConfigIndentation.readWhitespace(in: folder, for: document)
                    guard let edit = try EditorProjectWhitespaceEdit.plan(in: draft, selection: selection,
                        trimTrailing: rules.trimsTrailingWhitespace == true, finalNewline: rules.insertsFinalNewline)
                    else { return .unchanged }
                    return .whitespace(edit, try TextDocumentValue.edited(edit.replacement.text, format: format))
                }
            }
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard isCurrent() else { return }
            switch result {
            case .success(.indentation(let rules)):
                let insertion: EditorIndentationPreferences.Insertion? = switch rules.style {
                case .spaces: .spaces
                case .tabs: .tabs
                case nil: nil
                }
                let applied = surface.useProjectIndentation(insertion, size: rules.indentSize, tabWidth: rules.tabWidth)
                reportNavigation(applied ? "Using project indentation in this editor."
                    : "Enter an indentation and tab width from 1 to 16 columns in EditorConfig.")
            case .success(.whitespace(let edit, let value)):
                let trimmed = edit.trimmedLines
                let endings = edit.finalNewlines
                var details = [String]()
                if trimmed == 1 { details.append("Trim trailing whitespace on one line.") }
                else if trimmed > 0 { details.append("Trim trailing whitespace on \(trimmed.formatted()) lines.") }
                if endings > 0 { details.append("Add a final line break.") }
                else if endings == -1 { details.append("Remove the final line break.") }
                else if endings < 0 { details.append("Remove \((-endings).formatted()) final line breaks.") }
                let title = "Apply Project Whitespace"
                let sheet = NativeChoiceSheet<Bool>(title: title, heading: "EditorConfig Changes", rows: [
                    .init(title: details.joined(separator: " "), detail: "The changes stay in your draft until you save.", value: true)
                ], primary: .init(title: "Apply") { _, _ in true },
                   size: .init(width: 560, height: 245), fitsShortList: true)
                guard await sheet.choose(in: parent) == true else { return }
                if sheet.isReturningKeyFocus { parent.makeKeyAndOrderFront(nil) }
                guard isCurrent(), parent.makeFirstResponder(surface.textView) else { return }
                let applied = surface.applyTextReplacement(edit.replacement, expecting: value, action: title)
                reportNavigation(applied ? "Applied the project’s whitespace rules." : "The whitespace changes could not be applied.")
            case .success(.unchanged):
                reportNavigation("The draft already matches the project’s whitespace rules.")
            case .failure(let failure):
                let message: String = switch failure as? LocalEditorConfigIndentation.Failure {
                case .outsideFolder: "Choose a project folder that contains this file."
                case .tooComplex: "The project’s EditorConfig rules exceed the size or complexity this editor can apply."
                case .invalidConfiguration: "Check the project’s EditorConfig section and value syntax."
                case .noRules: change == .indentation ? "No applicable indentation rules were found in this project."
                    : "No applicable whitespace rules were found in this project."
                default:
                    if case .tooLarge = failure as? EditorProjectWhitespaceEdit.Failure {
                        "Apply Project Whitespace supports drafts up to 256 KiB."
                    } else if failure is EditorProjectWhitespaceEdit.Failure || failure is TextDocumentFailure {
                        "The whitespace changes could not be applied to this draft."
                    } else { "The local EditorConfig files could not be read." }
                }
                reportNavigation(message)
            }
            parent.makeFirstResponder(surface.textView)
        }
    }

    @objc func convertIndentation(_ item: NSMenuItem) {
        guard validateUserInterfaceItem(item), let conversion = EditorIndentationConversion(rawValue: item.tag),
              window?.makeFirstResponder(surface.textView) == true else { return }
        surface.lineCommands.perform(.convertIndentation(conversion, width: surface.indentationPreferences.tabStopColumns,
            language: selectedSyntaxLanguage ?? .plain))
    }

    func lineEndingCommands() -> [NSMenuItem] {
        TextDocumentFormat.LineEnding.allCases.map { ending in
            let title = ending == .lf ? "LF (macOS and Unix)" : "CRLF (Windows)"
            let item = BrowserMenus.item(title, #selector(chooseLineEnding(_:)), target: self)
            item.tag = ending.rawValue
            return item
        }
    }

    @objc func showLineEndingMenu(_ sender: NSButton) {
        guard canChangeDraftOptions, surface.canChooseLineEnding else { return }
        let menu = NSMenu(title: "Line Endings")
        lineEndingCommands().forEach(menu.addItem)
        menu.popUp(positioning: nil, at: .init(x: 0, y: sender.bounds.maxY), in: sender)
    }

    @objc func chooseLineEnding(_ item: NSMenuItem) {
        guard validateUserInterfaceItem(item), let value = TextDocumentFormat.LineEnding(rawValue: item.tag),
              window?.makeFirstResponder(surface.textView) == true else { return }
        surface.chooseLineEnding(value)
    }

    func schemaCommands() -> [NSMenuItem] {
        let choose = BrowserMenus.item("Check Against JSON Schema…", #selector(checkDocumentSyntax(_:)), target: self)
        choose.tag = 1
        let check = BrowserMenus.item("Check Against Current JSON Schema", #selector(checkDocumentSyntax(_:)), target: self)
        check.tag = 2
        let details = BrowserMenus.item("Schema Details", #selector(showJSONSchemaDetails(_:)), target: self)
        var items = [choose, check, details]
        if readReferencedJSONSchema != nil {
            let referenced = BrowserMenus.item("Check Referenced Local Schema", #selector(checkDocumentSyntax(_:)), target: self)
            referenced.tag = 6
            items.insert(referenced, at: 0)
        }
        if !readOnlyPresentation {
            items += [.separator(),
                BrowserMenus.item("Complete from JSON Schema…", #selector(completeWithJSONSchema(_:)), target: self),
                BrowserMenus.item("Forget Local JSON Schema", #selector(forgetJSONSchema(_:)), target: self)]
        }
        return items
    }

    func updateSchemaButton() {
        let schema = supportsJSONFormatting ? jsonSchemaSnapshot : nil
        let wasHidden = schemaButton.isHidden
        schemaButton.isHidden = !supportsJSONFormatting || schema == nil && readReferencedJSONSchema == nil
        schemaButton.toolTip = schema.map { $0.fileName ?? "Local JSON schema" } ?? "Choose or check a JSON schema"
        schemaButton.setAccessibilityValue(schema?.fileName)
        if wasHidden != schemaButton.isHidden {
            window?.recalculateKeyViewLoop()
            if !schemaButton.isHidden { ToolContentMotion.reveal(schemaButton, movesContent: false) }
        }
    }

    @objc func showSchemaMenu(_ sender: NSButton) {
        guard supportsJSONFormatting, let window, !closing,
              window.isKeyWindow, window.attachedSheet == nil, navigationChoice == nil,
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
              window.makeFirstResponder(surface.textView) else { return }
        let menu = NSMenu(title: "JSON Schema")
        if let schema = jsonSchemaSnapshot { menu.addItem(.sectionHeader(title: schema.fileName ?? "Local JSON Schema")) }
        schemaCommands().forEach(menu.addItem)
        menu.popUp(positioning: nil, at: .init(x: 0, y: sender.bounds.maxY), in: sender)
    }

    var canCompleteWithJSONSchema: Bool {
        canChooseNavigationTarget && supportsJSONFormatting && surface.textView.isEditable
            && !surface.textView.hasMarkedText() && surface.textView.selectedRanges.count == 1
    }

    var canInspectJSONSchema: Bool {
        canChooseNavigationTarget && supportsJSONFormatting && jsonSchemaSnapshot != nil
            && !surface.textView.hasMarkedText() && surface.textView.selectedRanges.count == 1
    }

    var canShowDocumentStatistics: Bool {
        !closing && !documentWorking && navigationChoice == nil && window?.isKeyWindow == true
            && window?.attachedSheet == nil && surface.canGoToLine && !surface.textView.hasMarkedText()
    }

    @objc func showDocumentStatistics(_ sender: Any?) {
        guard canShowDocumentStatistics, let parent = window else { return }
        let alreadyOpen = contextPopover?.contentViewController is EditorTextStatisticsPopover
        closeContextPopover()
        if alreadyOpen { return }
        let text = surface.textView.string, generation = surface.generation, format = surface.documentFormat
        let ranges = surface.textView.selectedRanges.map(\.rangeValue)
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let worker = Task.detached(priority: .userInitiated) {
                try EditorTextStatistics.measure(text, format: format, selected: ranges)
            }
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard let self, let parent, !Task.isCancelled, !closing, !documentWorking, window === parent,
                  parent.isKeyWindow, parent.attachedSheet == nil, surface.generation == generation,
                  surface.documentFormat == format, surface.textView.selectedRanges.map(\.rangeValue) == ranges,
                  !surface.textView.hasMarkedText() else { return }
            guard case .success(let statistics) = result else {
                reportNavigation("Document statistics are unavailable for the current draft or selection.")
                return
            }
            let content = EditorTextStatisticsPopover(statistics, generation: generation, format: format, ranges: ranges)
            _ = showContextPopover(content, relativeTo: position.bounds, in: position, edge: .maxY)
        }
    }

    @objc func showJSONSchemaDetails(_ sender: Any?) {
        guard canInspectJSONSchema, let parent = window, let schema = jsonSchemaSnapshot else { return }
        let generation = surface.generation, language = selectedSyntaxLanguage
        let selection = surface.textView.selectedRange(), text = surface.textView.string
        closeContextPopover()
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let worker = Task.detached(priority: .userInitiated) {
                try LocalJSONSchemaCompletion.details(in: text, selection: selection,
                    allowsComments: language == .jsonc, preparedSchema: schema.preparation())
            }
            let response = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard let self, let parent, !Task.isCancelled, !closing, window === parent, parent.isKeyWindow,
                  parent.firstResponder === surface.textView, parent.attachedSheet == nil,
                  surface.generation == generation, selectedSyntaxLanguage == language, jsonSchemaSnapshot?.id == schema.id,
                  surface.textView.selectedRanges.count == 1, surface.textView.selectedRange() == selection,
                  !surface.textView.hasMarkedText(), !schemaButton.isHidden else { return }
            switch response {
            case .success(.available(let details)):
                let content = EditorSchemaDetails(details, generation: generation, selection: selection)
                if !showContextPopover(content, relativeTo: schemaButton.bounds, in: schemaButton, edge: .maxY) {
                    reportNavigation("Open Schema Details again when the editor is visible.")
                }
            case .success(.unavailable(let message)): reportNavigation(message)
            case .failure: reportNavigation("Schema details stopped.")
            }
        }
    }

    @objc func forgetJSONSchema(_ sender: Any?) {
        guard canChooseNavigationTarget, jsonSchemaSnapshot != nil else { return }
        jsonSchemaSnapshot = nil
        reportNavigation("Local JSON schema removed.")
    }

    var importExtractionLanguage: SourceImportLanguage? {
        switch selectedSyntaxLanguage {
        case .swift: .swift
        case .python: .python
        case .javascript: .javascript
        case .typescript: .typescript
        case .rust: .rust
        case .go: .go
        case .c, .cpp, .objectiveC, .objectiveCPP: .cFamily
        default: nil
        }
    }

    @objc func goToDocumentImport(_ sender: Any?) {
        guard canChooseNavigationTarget, surface.canGoToLine, !surface.textView.hasMarkedText(),
              let language = importExtractionLanguage, let parent = window else { return }
        let generation = surface.generation
        let imports = SourceImportExtractor.extract(from: surface.textView.string, language: language)
        guard let first = imports.first else {
            reportNavigation("No imports or includes found in this file.")
            return
        }
        if imports.count == 1 {
            surface.goToTextOffset(first.utf16Offset, generation: generation)
            return
        }
        let rows = imports.map { item in
            NativeChoiceSheet<SourceImportItem>.Row(
                title: "\(item.module) · Line \(item.line.formatted())",
                detail: item.rawStatement,
                value: item
            )
        }
        let caret = surface.textView.selectedRange().location
        let selected = imports.firstIndex { $0.utf16Offset >= caret } ?? 0
        let sheet = NativeChoiceSheet<SourceImportItem>(
            title: "Jump to Import",
            heading: "Imports in This File",
            confirm: "Go to Import",
            rows: rows,
            initialSelection: selected
        )
        chooseNavigationTarget(in: parent, using: sheet, generation: generation) { [weak self] (item: SourceImportItem) in
            self?.surface.goToTextOffset(item.utf16Offset, generation: generation)
        }
    }

    static func chooseJSONSchema(in parent: NSWindow, directory: URL?, prompt: String) async -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Choose a Local JSON Schema"
        panel.prompt = prompt
        panel.allowedContentTypes = [.json]
        panel.resolvesAliases = false
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let directory { panel.directoryURL = directory }
        let response = await withTaskCancellationHandler {
            await panel.beginSheetModal(for: parent)
        } onCancel: {
            Task { @MainActor in panel.cancel(nil) }
        }
        return response == .OK ? panel.url : nil
    }

    @objc func completeWithJSONSchema(_ sender: Any?) {
        guard canCompleteWithJSONSchema, let parent = window else { return }
        let generation = surface.generation, language = selectedSyntaxLanguage
        let selection = surface.textView.selectedRange(), text = surface.textView.string
        guard text.utf8.count <= LocalJSONSchemaCompletion.maximumDocumentBytes else {
            reportNavigation("Schema completion supports JSON documents up to 128 KiB.")
            return
        }
        let retainedSchema = jsonSchemaSnapshot
        let schemaDirectory = diskComparisonSource?()?.localURL?.deletingLastPathComponent()
        let format = surface.documentFormat
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let parent else { return }
            var schemaFile: URL?
            if retainedSchema == nil {
                guard let selected = await Self.chooseJSONSchema(in: parent, directory: schemaDirectory,
                                                                 prompt: "Use Schema") else { return }
                schemaFile = selected
            }
            guard let self else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !closing && window === parent && parent.isVisible && parent.attachedSheet == nil
                    && (parent.isKeyWindow || NSApp.keyWindow == nil)
                    && surface.generation == generation && selectedSyntaxLanguage == language
                    && surface.textView.selectedRanges.count == 1 && surface.textView.selectedRange() == selection
                    && surface.textView.isEditable && !surface.textView.hasMarkedText()
                    && surface.textView.string.utf16.elementsEqual(text.utf16)
            }
            guard isCurrent() else { return }
            let source = schemaFile
            let worker = Task.detached(priority: .userInitiated) { () throws -> (LocalJSONSchemaCompletion.Result, EditorJSONSchemaSnapshot?) in
                let schema: EditorJSONSchemaSnapshot
                if let retainedSchema { schema = retainedSchema }
                else if let source {
                    switch try LocalJSONCheck.readSchema(source) {
                    case .loaded(let snapshot): schema = .init(text: snapshot, fileName: source.lastPathComponent)
                    case .unavailable(let message): return (.unavailable(message), nil)
                    }
                } else { return (.unavailable("Choose a local JSON schema first."), nil) }
                let suggestions = try LocalJSONSchemaCompletion.suggest(in: text, selection: selection,
                    allowsComments: language == .jsonc, preparedSchema: schema.preparation())
                return (suggestions, schema)
            }
            let prepared = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard isCurrent() else { return }
            switch prepared {
            case .failure:
                reportNavigation("Schema completion stopped.")
            case .success((.unavailable(let message), let schema)):
                jsonSchemaSnapshot = schema
                reportNavigation(message)
            case .success((.suggestions(let plan), let schema)):
                jsonSchemaSnapshot = schema
                let property = plan.kind == .property
                guard !plan.candidates.isEmpty else {
                    reportNavigation(property ? "No unused schema properties match this name."
                                              : "No declared schema values match here.")
                    return
                }
                let (sheet, action) = Self.makeSchemaCompletionChoice(plan)
                guard let chosen = await sheet.choose(in: parent), isCurrent(),
                      let target = Range(plan.range, in: text),
                      let result = try? TextDocumentValue.edited(text.replacingCharacters(in: target, with: chosen.replacement), format: format)
                else { return }
                let caret = chosen.selectionInReplacement
                let replacement = EditorIndentationReplacement(range: plan.range, text: chosen.replacement,
                    selection: .init(location: plan.range.location + caret.location, length: caret.length))
                if surface.applyTextReplacement(replacement, expecting: result, action: action) {
                    reportNavigation(property ? "Inserted schema property." : "Inserted schema value.")
                }
            }
        }
    }

    static func makeSchemaCompletionChoice(_ plan: LocalJSONSchemaCompletion.Plan)
        -> (sheet: NativeChoiceSheet<LocalJSONSchemaCompletion.Candidate>, action: String) {
        let property = plan.kind == .property
        let action = property ? "Complete JSON Property" : "Complete JSON Value"
        let heading = property ? "Properties from the Local Schema" : "Values from the Local Schema"
        let confirm = property ? "Insert Property" : "Insert Value"
        let rows = plan.candidates.map { candidate in
            var details: [String] = []
            if property {
                details.append(candidate.required ? "Required" : "Optional")
                if !candidate.types.isEmpty { details.append(candidate.types.joined(separator: " or ")) }
                if let value = candidate.declaredPropertyDefault { details.append("Default " + value) }
                if let summary = candidate.summary { details.append(summary) }
            } else if let hint = candidate.hint {
                details.append(hint == .defaultValue ? "Default" : "Example")
            }
            return NativeChoiceSheet<LocalJSONSchemaCompletion.Candidate>.Row(title: candidate.name,
                detail: details.joined(separator: " · "), value: candidate, help: property ? candidate.summary : nil)
        }
        let filter = rows.count > 8 ? (property ? "Filter properties" : "Filter values") : nil
        if plan.candidates.contains(where: { $0.declaredPropertyDefault != nil }) {
            return (.init(title: action, heading: heading, rows: rows,
                primary: .init(title: confirm) { candidate, useDefault in
                    useDefault ? candidate.insertingDeclaredDefault() : candidate
                },
                option: .init(title: "Use declared defaults",
                    help: "Insert a checked default value when the schema declares one for the new property.", initial: true),
                filterPrompt: filter, size: .init(width: 480, height: filter == nil ? 285 : 325), fitsShortList: (1...2).contains(rows.count)), action)
        }
        return (.init(title: action, heading: heading, confirm: confirm, rows: rows,
                      note: property ? nil : plan.candidates.first?.summary, filterPrompt: filter), action)
    }

    var canGoToIssue: Bool {
        !closing && navigationChoice == nil
            && window?.isKeyWindow == true && window?.attachedSheet == nil
            && (window?.firstResponder as? NSTextView)?.hasMarkedText() != true
            && surface.textView.selectedRanges.count == 1 && !surface.issues.isEmpty
    }

    var supportsJSONPointerNavigation: Bool { supportsJSONFormatting || selectedSyntaxLanguage == .json5 }

    var canUseJSONPointer: Bool {
        canChooseNavigationTarget && supportsJSONPointerNavigation && surface.canGoToLine
            && surface.textView.selectedRanges.count == 1 && !surface.textView.hasMarkedText()
    }

    var canCopyJSONPointer: Bool {
        guard let preview = focusedDocumentPreview else { return canUseJSONPointer }
        return canNavigateEditorAreas && supportsJSONFormatting && preview.canNavigate
            && window?.firstResponder === preview.structure && preview.structure?.selectedJSONPointerOffset != nil
    }

    var canUseJSONRecordPointer: Bool {
        selectedSyntaxLanguage == .jsonLines && canChooseNavigationTarget && surface.canGoToLine
            && surface.textView.selectedRanges.count == 1 && !surface.textView.hasMarkedText()
    }

    var xmlXPathSelection: NSRange? {
        guard selectedSyntaxLanguage == .xml else { return nil }
        return navigationSourceSelection(in: [.xml, .propertyList])
    }

    var tomlPathSelection: NSRange? {
        guard selectedSyntaxLanguage == .toml else { return nil }
        return navigationSourceSelection(in: [.toml])
    }

    func canGoToSourceReference(in language: TextSyntaxLanguage?) -> Bool {
        selectedSyntaxLanguage == language && canChooseNavigationTarget && surface.canGoToLine && !surface.textView.hasMarkedText()
    }

    @objc func goToTOMLKeyPath(_ sender: Any?) {
        goToSourceReference(in: .toml, title: "Go to TOML Key Path", confirm: "Go to Key",
            message: "Enter a path such as server.port or 'local.host'.address.", field: "Key path", maximumBytes: 4_096) { path, text in
            switch try EditorTOMLOutline.location(of: path, in: text) {
            case .found(let offset): return .found(offset, "Found the TOML key.")
            case .invalidPath: return .notice("Use a series of bare or quoted TOML keys separated by dots.")
            case .missing: return .notice("This path does not match an explicit key or table in this draft.")
            case .arrayTable: return .notice("Choose a key outside an array of tables.")
            case .ambiguous: return .notice("More than one TOML entry has this key path.")
            case .unavailable: return .notice("The current TOML structure couldn’t be read. Check its syntax and try again.")
            }
        }
    }

    @objc func goToElementXPath(_ sender: Any?) {
        let propertyList = documentPreviewFormat == .propertyList
        let encoding = surface.documentFormat.encoding
        goToSourceReference(in: .xml, title: "Go to Element XPath", confirm: "Go to Element",
            message: "Paste a path from Copy Element XPath to find its element in this draft.",
            field: "Element XPath", maximumBytes: EditorMarkupSyntax.maximumXPathBytes) { path, text in
            switch try EditorMarkupSyntax.location(ofElementXPath: path, in: text, propertyList: propertyList, encoding: encoding) {
            case .found(let offset): return .found(offset, "Found the XML element.")
            case .noElement: return .notice("This path does not match an element. Paste an exact path from Copy Element XPath.")
            case .unavailable(let reason): return .notice(reason)
            }
        }
    }

    @objc func goToSubtitleTime(_ sender: Any?) {
        guard let language = selectedSyntaxLanguage, let format = EditorSubtitleSyntax.Format(language) else { return }
        let hint = "Enter a time such as 01:25, 01:25.500, or 02:01:25.500."
        goToSourceReference(in: language, title: "Go to Subtitle Time", confirm: "Go to Cue",
            message: hint, field: "Time", maximumBytes: 24, validate: {
                EditorSubtitleSyntax.navigationTime($0, format: format) == nil ? hint : nil
            }) { input, text in
            guard let time = EditorSubtitleSyntax.navigationTime(input, format: format) else { return .notice(hint) }
            switch try EditorSubtitleSyntax.locateCue(in: text, format: format, at: time) {
            case .active(let offset, 1): return .found(offset, "Found the cue at this time.")
            case .active(let offset, let count): return .found(offset, "\(count) cues overlap here. Jumped to the first in the draft.")
            case .outsideCues: return .notice("No subtitle cue is active at this time.")
            case .invalidDraft: return .notice("Check the cue timing marked in the draft and try again.")
            case .limited: return .notice("This draft is too large to check every cue.")
            }
        }
    }

    var supportsXMLReferenceNavigation: Bool {
        selectedSyntaxLanguage == .xml && documentPreviewFormat != .propertyList
    }

    @objc func goToXMLElementID(_ sender: Any?) {
        guard supportsXMLReferenceNavigation else { return }
        let encoding = surface.documentFormat.encoding
        let maximum = EditorXMLReferences.maximumIDInputBytes
        goToSourceReference(in: .xml, title: "Go to Element ID", confirm: "Go to Element",
            message: "Find an id or xml:id value in this draft.", field: "Element ID", maximumBytes: maximum, validate: { input in
                input.utf8.count > maximum || EditorXMLReferences.requestedID(input) == nil
                    ? "Enter an element ID, such as details or #details." : nil
            }) { id, text in
                switch try EditorXMLReferences.find(.id(id), in: text, encoding: encoding) {
                case .unavailable(let reason): return .notice(reason)
                case .matches(_, let rows, _):
                    guard let first = rows.first else { return .notice("No matching element ID was found in this draft.") }
                    return .found(first.offset, "Found the XML element ID.")
                }
            }
    }

    enum SourceReferenceLookup: Sendable {
        case found(Int, String), notice(String)
    }

    func goToSourceReference(in language: TextSyntaxLanguage, title: String, confirm: String, message: String,
        field: String, maximumBytes: Int, validate: ((String) -> String?)? = nil,
        lookup: @escaping @Sendable (String, String) throws -> SourceReferenceLookup) {
        guard canGoToSourceReference(in: language), let parent = window else { return }
        let text = surface.textView.string, generation = surface.generation
        let selection = surface.textView.selectedRange()
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let parent, !Task.isCancelled else { return }
            let sheet = NativeTextInputSheet(title: title, confirmTitle: confirm, message: message, initial: "", fieldLabel: field, validate: validate ?? {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || $0.utf8.count > maximumBytes ? "Enter a path." : nil
            })
            guard let input = await sheet.choose(in: parent), !Task.isCancelled else { return }
            let work = Task.detached(priority: .userInitiated) { try lookup(input, text) }
            let result = await withTaskCancellationHandler { try? await work.value } onCancel: { work.cancel() }
            guard let self, let result, !Task.isCancelled, !closing, window === parent,
                  parent.isKeyWindow || NSApp.keyWindow == nil, parent.attachedSheet == nil,
                  selectedSyntaxLanguage == language, surface.generation == generation,
                  surface.textView.selectedRange() == selection, !surface.textView.hasMarkedText() else { return }
            switch result {
            case .found(let offset, let success):
                if surface.goToTextOffset(offset, generation: generation) { reportNavigation(success) }
            case .notice(let notice): reportNavigation(notice)
            }
        }
    }

    var selectedCitationKey: String? {
        guard !closing, navigationChoice == nil, selectedSyntaxLanguage == .bibtex,
              navigationSourceSelection(in: []) != nil else { return nil }
        return surface.currentSearchScope?.name
    }

    @objc func copyCitationKey(_ sender: Any?) {
        guard let key = selectedCitationKey else { return }
        let clipboard = navigationPasteboard
        copyNavigationReference(key, to: clipboard, expectedRevision: clipboard.changeCount,
            kind: "citation key", success: "Copied the citation key.")
    }

    func navigationSourceSelection(in structureFormats: [EditorDocumentPreview.Format]) -> NSRange? {
        guard let parent = window, parent.isKeyWindow, parent.attachedSheet == nil, !surface.textView.hasMarkedText() else { return nil }
        if let preview = focusedDocumentPreview {
            guard let format = documentPreviewFormat, structureFormats.contains(format), preview.canNavigate,
                  parent.firstResponder === preview.structure, let offset = preview.structure?.selectedSource?.offset else { return nil }
            return .init(location: offset, length: 0)
        }
        guard parent.firstResponder === surface.textView, surface.textView.selectedRanges.count == 1 else { return nil }
        return surface.textView.selectedRange()
    }

    @objc func copyTOMLKeyPath(_ sender: Any?) {
        guard !closing, navigationChoice == nil, let selection = tomlPathSelection,
              let parent = window, let responder = parent.firstResponder else { return }
        let text = surface.textView.string, generation = surface.generation
        let clipboard = navigationPasteboard, revision = clipboard.changeCount
        navigationChoice = Task { [weak self, weak parent, weak responder] in
            defer { self?.navigationChoice = nil }
            let work = Task.detached(priority: .userInitiated) { try EditorTOMLOutline.keyPath(in: text, selection: selection) }
            let result = await withTaskCancellationHandler { try? await work.value } onCancel: { work.cancel() }
            guard let self, let parent, let responder, let result, !Task.isCancelled, !closing,
                  window === parent, parent.firstResponder === responder, surface.generation == generation,
                  tomlPathSelection == selection else { return }
            switch result {
            case .found(let path):
                copyNavigationReference(path, to: clipboard, expectedRevision: revision, kind: "TOML key path", success: "Copied the TOML key path.")
            case .noKey: reportNavigation("Select a TOML key or table, or place the caret within its value.")
            case .arrayTable: reportNavigation("This key belongs to an array of tables. Choose a key outside that array.")
            case .ambiguous: reportNavigation("More than one TOML entry has this key path.")
            case .unavailable: reportNavigation("The current TOML structure couldn’t be read. Check its syntax and try again.")
            }
        }
    }

    @objc func copyElementXPath(_ sender: Any?) {
        guard !closing, navigationChoice == nil, let selection = xmlXPathSelection,
              let parent = window, let responder = parent.firstResponder else { return }
        let text = surface.textView.string, generation = surface.generation
        let propertyList = documentPreviewFormat == .propertyList
        let encoding = surface.documentFormat.encoding
        let clipboard = navigationPasteboard, revision = clipboard.changeCount
        navigationChoice = Task { [weak self, weak parent, weak responder] in
            defer { self?.navigationChoice = nil }
            let work = Task.detached(priority: .userInitiated) {
                try EditorMarkupSyntax.elementXPath(in: text, selection: selection, propertyList: propertyList, encoding: encoding)
            }
            let result = await withTaskCancellationHandler { try? await work.value } onCancel: { work.cancel() }
            guard let self, let parent, let responder, let result, !Task.isCancelled, !closing,
                  window === parent, parent.firstResponder === responder, surface.generation == generation,
                  xmlXPathSelection == selection else { return }
            switch result {
            case .found(let path):
                copyNavigationReference(path, to: clipboard, expectedRevision: revision, kind: "XPath", success: "Copied the element XPath.")
            case .noElement: reportNavigation("Select an XML element or place the caret inside it.")
            case .unavailable(let reason): reportNavigation(reason)
            }
        }
    }

    var navigationPasteboard: NSPasteboard {
        #if DEBUG
        if let navigationPasteboardForVerification { return navigationPasteboardForVerification }
        #endif
        return .general
    }

    func copyNavigationReference(_ value: String, to clipboard: NSPasteboard, expectedRevision: Int?,
                                         kind: String, success: String) {
        guard navigationPasteboard === clipboard, clipboard.changeCount == expectedRevision else {
            reportNavigation("The clipboard changed. Copy the \(kind) again.")
            return
        }
        clipboard.clearContents()
        reportNavigation(clipboard.setString(value, forType: .string) ? success : "Could not write the \(kind) to the clipboard.")
    }

    enum JSONNavigationAction: Int, Sendable { case jump, copy, follow, followDocumentPointer }

    enum JSONNavigationResult: Sendable {
        case jump(LocalJSONPointer.Lookup<Int>), copy(LocalJSONPointer.Lookup<String>)
        case reference(LocalJSONCheck.SchemaReferenceLocation)
        case documentPointer(LocalJSONPointer.Lookup<Int>)
    }

    @objc func performJSONPointer(_ sender: NSMenuItem) {
        guard let action = JSONNavigationAction(rawValue: sender.tag), action == .jump || action == .copy else { return }
        performJSONNavigation(action)
    }

    @objc func followJSONDocumentReference(_ sender: Any?) { performJSONNavigation(.followDocumentPointer) }

    var canFollowYAMLDocumentReference: Bool {
        selectedSyntaxLanguage == .yaml && canChooseNavigationTarget && surface.canGoToLine
            && window?.firstResponder === surface.textView && surface.textView.selectedRanges.count == 1
            && !surface.textView.hasMarkedText()
    }

    func performJSONNavigation(_ action: JSONNavigationAction) {
        let record = selectedSyntaxLanguage == .jsonLines
        let yaml = action == .followDocumentPointer && selectedSyntaxLanguage == .yaml
        let canNavigate = if yaml { canFollowYAMLDocumentReference }
            else if action == .follow { supportsJSONFormatting && canUseJSONPointer }
            else if record { canUseJSONRecordPointer }
            else { action == .copy ? canCopyJSONPointer : canUseJSONPointer }
        guard canNavigate, let parent = window else { return }
        let preview = action == .copy && !record ? focusedDocumentPreview : nil
        let generation = surface.generation, language = selectedSyntaxLanguage
        let selection = preview?.structure?.selectedJSONPointerOffset.map { NSRange(location: $0, length: 0) }
            ?? surface.textView.selectedRange()
        let text = surface.textView.string
        let clipboard = action == .copy ? navigationPasteboard : nil
        let revision = clipboard?.changeCount
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let parent, !Task.isCancelled else { return }
            let pointer: LocalJSONPointer?
            if action == .jump {
                func input(_ value: String) -> LocalJSONPointer? {
                    LocalJSONPointer(value) ?? LocalJSONPointer(uriFragment: value)
                }
                let sheet = NativeTextInputSheet(title: record ? "Go to JSON Pointer in Record" : "Go to JSON Pointer", confirmTitle: "Go to Value",
                    message: "Enter a path such as /services/0/name or #/services/0/name.", initial: "", fieldLabel: "JSON Pointer",
                    hint: record ? "Leave the field empty to go to the root of this record."
                        : "Leave the field empty to go to the document root.") {
                    input($0) == nil ? "Use a slash before each key or array index. URI fragments start with #." : nil
                }
                guard let path = await sheet.choose(in: parent), let chosen = input(path),
                      !Task.isCancelled else { return }
                pointer = chosen
            } else { pointer = nil }
            let work = Task.detached(priority: .userInitiated) { () throws -> JSONNavigationResult in
                if yaml { return .documentPointer(try EditorYAMLBlockStructure.localReference(in: text, selected: selection)) }
                if record {
                    if let pointer { return .jump(try pointer.location(inJSONRecord: text, containing: selection)) }
                    if action == .followDocumentPointer {
                        return .documentPointer(try LocalJSONPointer.referencedValue(inJSONRecord: text, at: selection))
                    }
                    return .copy(try LocalJSONPointer.containingInJSONRecord(selection, in: text))
                }
                let comments = language == .jsonc, json5 = language == .json5
                if let pointer { return .jump(try pointer.location(in: text, allowsComments: comments, allowsJSON5: json5)) }
                if action == .follow {
                    return .reference(try LocalJSONCheck.locateSchemaReference(at: selection, in: text, allowsComments: language == .jsonc))
                }
                if action == .followDocumentPointer {
                    return .documentPointer(try LocalJSONPointer.referencedValue(at: selection, in: text,
                        allowsComments: comments, allowsJSON5: json5))
                }
                return .copy(try LocalJSONPointer.containing(selection, in: text, allowsComments: comments, allowsJSON5: json5))
            }
            let result = await withTaskCancellationHandler { try? await work.value } onCancel: { work.cancel() }
            guard let self, let result, !Task.isCancelled, !closing, parent === window,
                  parent.isKeyWindow || NSApp.keyWindow == nil, parent.attachedSheet == nil,
                  surface.generation == generation, selectedSyntaxLanguage == language,
                  !surface.textView.hasMarkedText() else { return }
            if let preview {
                guard parent.isKeyWindow, focusedDocumentPreview === preview, preview.canNavigate,
                      parent.firstResponder === preview.structure,
                      preview.structure?.selectedJSONPointerOffset == selection.location else { return }
            } else {
                guard surface.textView.selectedRanges.count == 1, surface.textView.selectedRange() == selection else { return }
                if action != .jump, !parent.isKeyWindow || parent.firstResponder !== surface.textView { return }
            }
            switch result {
            case .jump(.found(let offset)), .documentPointer(.found(let offset)):
                if surface.goToTextOffset(offset, generation: generation) {
                    reportNavigation(yaml ? "Found the YAML value." : "Found the JSON value.")
                }
            case .reference(.found(let offset)):
                if surface.goToTextOffset(offset, generation: generation) { reportNavigation("Found the local schema rule.") }
            case .reference(.noReference): reportNavigation("Place the caret on a local $ref to find its schema rule.")
            case .reference(.unavailable(let message)): reportNavigation(message)
            case .copy(.found(let path)):
                if let clipboard {
                    let root = record ? "this record’s root" : "the document root"
                    copyNavigationReference(path, to: clipboard, expectedRevision: revision, kind: "pointer",
                        success: path.isEmpty ? "Copied the empty pointer for \(root)." : "Copied JSON pointer.")
                }
            case .jump(.missing): reportNavigation(record ? "Choose a pointer that matches a value in this record."
                : "This pointer does not match a JSON value.")
            case .documentPointer(.missing):
                if yaml { reportNavigation("Select a quoted local $ref that points to a value in this YAML draft.") }
                else { reportNavigation(record ? "Select a $ref that points to a value in this record."
                    : "Select a $ref with a pointer such as #/services/0 that matches a value in this document.") }
            case .copy(.missing): reportNavigation("Place the caret within a JSON value to copy its pointer.")
            case .jump(.invalidDocument), .documentPointer(.invalidDocument), .copy(.invalidDocument):
                if yaml { reportNavigation("Check for repeated keys and use one complete YAML document.") }
                else { reportNavigation(record ? "Check this record for incomplete JSON or repeated keys before using a pointer."
                    : "Check JSON for incomplete syntax or repeated keys before using a pointer.") }
            case .jump(.limit), .documentPointer(.limit), .copy(.limit):
                reportNavigation(yaml ? "This draft exceeds the YAML navigation limit." : "This document or pointer exceeds the JSON navigation limit.")
            }
        }
    }

    var diagnosticFormatName: String { documentPreviewFormat?.name ?? selectedSyntaxLanguage?.title ?? "Draft" }

    func displayDiagnostics(_ presentation: EditorDiagnostics) {
        fileSidebar?.files?.refreshProblems()
        let issues = presentation.issues
        diagnosticActions.isHidden = issues.isEmpty
        issuesButton.isHidden = issues.isEmpty
        updateIssueRepair()
        guard let first = issues.first else { issuesButton.toolTip = nil; return }
        let count = presentation.hasMore ? "\(issues.count.formatted())+" : issues.count.formatted()
        let format = diagnosticFormatName
        let title = issues.count == 1 && !presentation.hasMore ? "\(format) issue" : "\(count) \(format) issues"
        issuesButton.title = title
        issuesButton.contentTintColor = InterfaceStatusTone.error.nativeColor
        issuesButton.toolTip = issues.count > 1 || presentation.hasMore ? "Review issues in this draft."
            : "Line \(first.line.formatted()), column \(first.column.formatted()). \(first.message)"
        issuesButton.setAccessibilityLabel(title)
        issuesButton.setAccessibilityHelp(issuesButton.toolTip)
    }

    var issueRepairAtCaret: EditorDiagnostic? {
        guard !closing, surface.textView.isEditable,
              !surface.textView.hasMarkedText(), surface.textView.selectedRanges.count == 1,
              let language = selectedSyntaxLanguage, let issue = surface.issues.first,
              issue.repair(in: language) != nil else { return nil }
        let caret = surface.textView.selectedRange()
        guard caret.length == 0,
              caret.location == issue.offset || issue.marksPreviousCharacter && caret.location == issue.offset - 1 else { return nil }
        return issue
    }

    func updateIssueRepair() {
        let issue = issueRepairAtCaret
        let hidden = issue == nil
        let message = issue?.message
        guard repairIssueButton.isHidden != hidden || repairIssueButton.toolTip != message else { return }
        repairIssueButton.isHidden = hidden
        repairIssueButton.toolTip = message
        let format = diagnosticFormatName
        repairIssueButton.setAccessibilityLabel(issue.map { "Fix \(format) issue. \($0.message)" } ?? "Fix Issue")
    }

    @objc func repairIssueAtCaret(_ sender: NSButton) {
        guard sender === repairIssueButton, let issue = issueRepairAtCaret else { return }
        surface.repairDiagnostic(issue, generation: surface.generation, reveal: false)
    }

    @objc func goToIssue(_ sender: NSMenuItem) {
        guard canGoToIssue, let direction = EditorJumpDirection(rawValue: sender.tag) else { return }
        let offset = surface.textView.selectedRange().location
        let issues = surface.issues
        let issue = direction == .next ? issues.first { $0.offset > offset } ?? issues.first
            : issues.last { $0.offset < offset } ?? issues.last
        if let issue { visitIssue(issue, generation: surface.generation) }
    }

    @objc func openIssues(_ sender: Any?) {
        guard canGoToIssue, let parent = window else { return }
        let presentation = surface.visibleDiagnostics, generation = surface.generation
        if (sender as? NSButton) === issuesButton, presentation.issues.count == 1, let issue = presentation.issues.first {
            visitIssue(issue, generation: generation)
            return
        }
        let title = "\(diagnosticFormatName) Issues"
        let count = issueCount(presentation.issues, more: presentation.hasMore)
        let offset = surface.textView.selectedRange().location
        let selected = presentation.issues.firstIndex { $0.offset == offset } ?? 0
        let sheet = makeIssueSheet(title: title, count: count, issues: presentation.issues, initialSelection: selected)
        let clipboard = navigationPasteboard, revision = clipboard.changeCount
        chooseNavigationTarget(in: parent, using: sheet, generation: generation) { [weak self] choice in
            guard let self, surface.visibleDiagnostics == presentation else { return }
            deliverIssueChoice(choice, generation: generation, clipboard: clipboard, revision: revision)
        }
    }

    func visitIssue(_ issue: EditorDiagnostic, generation: UUID) {
        if surface.goToDiagnostic(issue, generation: generation) { reportNavigation(issue.message) }
    }

    var currentXMLTagOutline: NativeTextEditorSurface.OutlinePresentation? {
        currentStructureOutline(for: .xml)
    }

    func currentStructureOutline(for syntax: TextSyntaxLanguage) -> NativeTextEditorSurface.OutlinePresentation? {
        guard canChooseNavigationTarget, selectedSyntaxLanguage == syntax, !surface.textView.hasMarkedText(),
              let outline = surface.outlinePresentation, outline.language == syntax,
              outline.generation == surface.generation else { return nil }
        return outline
    }

    func updateJSONReferenceCommand(_ item: NSMenuItem?, following: Bool) {
        let record = selectedSyntaxLanguage == .jsonLines
        let yaml = following && selectedSyntaxLanguage == .yaml
        item?.isHidden = !supportsJSONPointerNavigation && !record && !yaml
        if following {
            item?.title = if yaml { "Follow Local YAML Reference" }
                else { record ? "Follow JSON Pointer in Record" : "Follow JSON Pointer in $ref" }
        } else {
            item?.title = record ? "Find References in JSON Record…" : "Find References to JSON Value…"
        }
    }

    func updateLanguageCommands() {
        updateSchemaButton()
        updateDocumentTools()
        let markdown = selectedSyntaxLanguage == .markdown
        let previewFormat = documentPreviewFormat
        let go = ownMenu?.item(withTitle: "Go")?.submenu
        go?.item(withTitle: "Copy Notebook Cell Source")?.isHidden = previewFormat != .notebook
        updateJSONReferenceCommand(go?.items.first(where: { $0.action == #selector(followJSONDocumentReference(_:)) }), following: true)
        updateJSONReferenceCommand(go?.items.first(where: { $0.action == #selector(findJSONPointerReferences(_:)) }), following: false)
        go?.item(withTitle: "Go to TOML Key Path…")?.isHidden = selectedSyntaxLanguage != .toml
        go?.item(withTitle: "Go to Element XPath…")?.isHidden = selectedSyntaxLanguage != .xml
        go?.item(withTitle: "Find Links to HTML Anchor…")?.isHidden = selectedSyntaxLanguage != .html
        go?.item(withTitle: "Find CSS Custom Property References…")?.isHidden = selectedSyntaxLanguage?.isStylesheet != true
        go?.item(withTitle: "Go to Protobuf Type")?.isHidden = selectedSyntaxLanguage != .protobuf
        go?.item(withTitle: "Find Protobuf Type References…")?.isHidden = selectedSyntaxLanguage != .protobuf
        go?.item(withTitle: "Go to Prisma Type")?.isHidden = selectedSyntaxLanguage != .prisma
        go?.item(withTitle: "Find Prisma Type References…")?.isHidden = selectedSyntaxLanguage != .prisma
        go?.item(withTitle: "Go to SQL CTE Declaration")?.isHidden = selectedSyntaxLanguage != .sql
        go?.item(withTitle: "SQL Statements…")?.isHidden = selectedSyntaxLanguage != .sql
        go?.item(withTitle: "Go to GraphQL Fragment")?.isHidden = selectedSyntaxLanguage != .graphql
        go?.item(withTitle: "Find GraphQL Fragment Spreads…")?.isHidden = selectedSyntaxLanguage != .graphql
        go?.item(withTitle: "Find YAML Aliases…")?.isHidden = selectedSyntaxLanguage != .yaml
        go?.item(withTitle: "Find CMake References…")?.isHidden = selectedSyntaxLanguage != .cmake
        go?.item(withTitle: "Go to CMake Definition")?.isHidden = selectedSyntaxLanguage != .cmake
        go?.item(withTitle: "Go to Referenced Cargo Feature")?.isHidden = !supportsCargoFeatures
        go?.item(withTitle: "Find Makefile Dependents…")?.isHidden = selectedSyntaxLanguage != .makefile
        go?.item(withTitle: "Find Ninja Rule Uses…")?.isHidden = selectedSyntaxLanguage != .ninja
        go?.item(withTitle: "Find nginx Upstream References…")?.isHidden = selectedSyntaxLanguage != .nginx
        go?.item(withTitle: "Find Docker Stage References…")?.isHidden = selectedSyntaxLanguage != .dockerfile
        go?.item(withTitle: "Review YAML Anchors…")?.isHidden = selectedSyntaxLanguage != .yaml
        go?.item(withTitle: "Review systemd Relationships…")?.isHidden = selectedSyntaxLanguage != .systemdUnit
        updateTaskfileCommands(in: go)
        updateYAMLDependencyCommands(in: go)
        go?.item(withTitle: "Find Name in Code…")?.isHidden = selectedSyntaxLanguage.map(EditorCodeNameSearch.supports) != true
        go?.item(withTitle: "Show Call Parameters…")?.isHidden = selectedSyntaxLanguage.map(EditorCallParameterQuery.supports) != true
        ownMenu?.item(withTitle: "View")?.submenu?.item(withTitle: "Review Markdown Links…")?.isHidden = selectedSyntaxLanguage != .markdown
        ownMenu?.item(withTitle: "View")?.submenu?.item(withTitle: "Review String Catalog…")?.isHidden = !supportsStringCatalogReview
        documentPreviewButton.isHidden = previewFormat == nil
        markdownFormatting.isHidden = !markdown || readOnlyPresentation
        htmlTagPicker.isHidden = selectedSyntaxLanguage != .html || readOnlyPresentation
        updateMarkdownFormatting()
        if let item = ownMenu?.item(withTitle: "View")?.submenu?.items.first(where: { $0.action == #selector(toggleDocumentPreview(_:)) }) {
            item.title = previewFormat?.title ?? "Document Preview"
            item.isHidden = previewFormat == nil
        }
        if let preview = documentViewport?.preview, preview.format != previewFormat { hideDocumentPreview(refresh: false) }
        updateDocumentPreviewButton(shown: documentViewport?.preview != nil)
        let edit = ownMenu?.item(withTitle: "Edit")?.submenu
        edit?.item(withTitle: "Format Swift Draft")?.isHidden = selectedToolchainSyntaxCheck != .swift || readOnlyPresentation
        updateCallArgumentMenu(edit?.items.first { $0.action == #selector(fillLanguageCallArguments(_:)) })
        edit?.item(withTitle: "Copy TOML Key Path")?.isHidden = selectedSyntaxLanguage != .toml
        if let item = edit?.items.first(where: { $0.action == #selector(copyInOtherSubtitleFormat(_:)) }) {
            updateSubtitleCopyCommand(item)
        }
        let jsonGroup = edit?.item(withTitle: "JSON")
        jsonGroup?.isHidden = !showsJSONMenu
        let json = jsonGroup?.submenu
        json?.item(withTitle: "Rename JSON Property…")?.isHidden = !supportsJSONFormatting
        updateJSONReferenceCommand(json?.items.first(where: { $0.action == #selector(findJSONPointerReferences(_:)) }), following: false)
        let surround = edit?.item(withTitle: "Surround Selection")?.submenu
        for style in EditorMarkdownFormat.allCases {
            surround?.item(withTitle: style.title)?.isHidden = !markdown && !(selectedSyntaxLanguage == .html && !style.key.isEmpty)
        }
        surround?.item(withTitle: "Insert Markdown Link…")?.isHidden = !markdown
        edit?.item(withTitle: "Markdown Text Style")?.isHidden = !markdown
        edit?.item(withTitle: "HTML Tags")?.isHidden = selectedSyntaxLanguage != .html
        let isXML = selectedSyntaxLanguage == .xml
        for title in ["Check XML Tags", "Check XML Syntax", "Check Property List", "Rename XML Element…", "Insert Missing XML End Tag"] {
            edit?.item(withTitle: title)?.isHidden = !isXML
        }
        edit?.item(withTitle: "Toggle Property List Boolean")?.isHidden = previewFormat != .propertyList
        edit?.item(withTitle: "Rename TOML Key…")?.isHidden = selectedSyntaxLanguage != .toml
        for check in OutlineSyntaxCheck.allCases {
            edit?.item(withTitle: check.presentation.title)?.isHidden = selectedSyntaxLanguage != check.presentation.language
        }
        edit?.item(withTitle: "Complete Name from Open Project Files…")?.isHidden = !supportsProjectNameCompletion
        if let item = edit?.items.first(where: { $0.tag == 7 && $0.action == #selector(checkDocumentSyntax(_:)) }) {
            let delimiter = previewFormat?.delimiter
            item.title = "Check " + (delimiter?.name ?? "Table")
            item.isHidden = delimiter == nil
        }
        edit?.item(withTitle: "Sort Rows…")?.isHidden = previewFormat?.delimiter == nil
    }

    var canRenameXMLElement: Bool {
        !readOnlyPresentation && !documentWorking && currentXMLTagOutline?.value.availability == .ready
    }

    var selectedPropertyListBoolean: EditorPropertyListStructure.BooleanValue? {
        guard !readOnlyPresentation, !documentWorking, canNavigateEditorAreas, surface.textView.isEditable,
              documentPreviewFormat == .propertyList, let preview = focusedDocumentPreview, preview.canNavigate else { return nil }
        return preview.structure?.selectedPropertyListBoolean
    }

    struct PropertyListBooleanCommand {
        let value: EditorPropertyListStructure.BooleanValue
        let generation: UUID
    }

    @objc func togglePropertyListBoolean(_ sender: Any?) {
        guard let target = selectedPropertyListBoolean else { return }
        if let command = (sender as? NSMenuItem)?.representedObject as? PropertyListBooleanCommand {
            guard command.generation == surface.generation, command.value == target else { return }
        }
        let text = surface.textView.string
        guard let edit = target.replacement(in: text), let range = Range(edit.range, in: text),
              let value = try? TextDocumentValue.edited(text.replacingCharacters(in: range, with: edit.text), format: surface.documentFormat),
              surface.applyTextReplacement(edit, expecting: value, action: target.action) else { return }
        window?.makeFirstResponder(surface.textView)
        reportNavigation(target.isTrue ? "Set property-list value to false." : "Set property-list value to true.")
    }

    var canRenameJSONProperty: Bool {
        guard !readOnlyPresentation, !documentWorking, canNavigateEditorAreas, supportsJSONFormatting,
              surface.textView.isEditable else { return false }
        if canChooseNavigationTarget { return surface.textView.selectedRanges.count == 1 }
        guard let preview = focusedDocumentPreview else { return false }
        return preview.canNavigate && preview.structure?.selectedJSONProperty != nil
    }

    @objc func findJSONPointerReferences(_ sender: Any?) {
        guard canUseJSONPointer || canUseJSONRecordPointer, let parent = window else { return }
        let selection = surface.textView.selectedRange(), comments = selectedSyntaxLanguage == .jsonc
        let record = selectedSyntaxLanguage == .jsonLines
        let json5 = selectedSyntaxLanguage == .json5
        reviewDraftChoice(in: parent, prepare: {
            if record { return try LocalJSONPointer.references(inJSONRecord: $0, to: selection) }
            return try LocalJSONPointer.references(to: selection, in: $0, allowsComments: comments, allowsJSON5: json5)
        }, makeChoice: { editor, result -> NativeChoiceSheet<NSRange>? in
            switch result {
            case .missing:
                editor.reportNavigation("Place the caret on the JSON value you want to find references to.")
            case .invalidDocument:
                editor.reportNavigation(record ? "Check this record for incomplete JSON or repeated keys before finding references."
                    : "Check JSON for incomplete syntax or repeated keys before finding references.")
            case .limit:
                editor.reportNavigation("This document or pointer exceeds the JSON navigation limit.")
            case .found(let references):
                guard !references.ranges.isEmpty else {
                    editor.reportNavigation(record ? "No $ref in this record points to the selected value."
                        : "No $ref in this draft points to the selected value.")
                    return nil
                }
                guard let lines = editor.surface.lineIndex else { return nil }
                let text = editor.surface.textView.string as NSString
                let rows = references.ranges.map { range -> NativeChoiceSheet<NSRange>.Row in
                    let location = lines.location(at: range.location)
                    let line = "Line \((location?.line ?? 1).formatted()), column \((location?.column ?? 1).formatted())"
                    let excerpt = EditorFindPlan.excerpt(for: range, in: text, lines: lines)?.text
                    return .init(title: excerpt ?? line, detail: excerpt == nil ? "" : line, value: range)
                }
                let note = references.hasMore ? "Showing the first \(rows.count.formatted()) references." : nil
                return .init(title: "References to JSON Value", heading: record ? "References in This Record" : "References in This Draft",
                    confirm: "Go to Reference",
                    rows: rows, note: note, filterPrompt: rows.count > 8 ? "Filter references" : nil)
            }
            return nil
        }, accept: { editor, range, generation in
            editor.surface.goToTextRange(range, generation: generation)
        })
    }

    @objc func findMatchingJSONProperties(_ sender: Any?) {
        guard canUseJSONPointer, let parent = window, parent.firstResponder === surface.textView else { return }
        let selection = surface.textView.selectedRange(), comments = selectedSyntaxLanguage == .jsonc
        reviewDraftChoice(in: parent, prepare: {
            try LocalJSONStructure.matchingProperties(in: $0, selecting: selection, allowsComments: comments)
        }, makeChoice: { editor, result -> NativeChoiceSheet<NSRange>? in
            switch result {
            case .noProperty:
                editor.reportNavigation("Select a JSON property name in this draft.")
            case .invalidDocument(let issue):
                editor.reportNavigation("Check JSON at line \(issue.line.formatted()). \(issue.message)")
            case .limit:
                editor.reportNavigation("This draft exceeds the size or complexity that property search can check.")
            case .matches(let matches, let hasMore):
                guard matches.count > 1 else {
                    editor.reportNavigation("This is the only property with this name in this draft.")
                    return nil
                }
                guard let lines = editor.surface.lineIndex else { return nil }
                let source = editor.surface.textView.string as NSString
                let rows = matches.map { match -> NativeChoiceSheet<NSRange>.Row in
                    let line = lines.location(at: match.range.location)?.line ?? 1
                    let excerpt = EditorFindPlan.excerpt(for: match.range, in: source, lines: lines)?.text
                    let path = match.pointer.map {
                        String(reflecting: String($0.prefix(160))) + ($0.count > 160 ? "…" : "")
                    }
                    let detail = "Line \(line.formatted())" + (match.isSelectedProperty ? " · Current property" : "")
                    return .init(title: path ?? excerpt ?? detail, detail: detail, value: match.range)
                }
                let next = matches.firstIndex(where: \.isSelectedProperty).map { ($0 + 1) % rows.count } ?? 0
                let note = hasMore ? "Showing the first \(rows.count.formatted()) properties." : nil
                return .init(title: "Matching JSON Properties", heading: "Matching Properties in This Draft",
                    confirm: "Go to Property", rows: rows, initialSelection: next, note: note,
                    filterPrompt: rows.count > 8 ? "Filter by JSON Pointer" : nil)
            }
            return nil
        }, accept: { editor, range, generation in
            editor.surface.goToTextRange(range, generation: generation)
        })
    }

    @objc func renameJSONProperty(_ sender: Any?) {
        guard canRenameJSONProperty, let parent = window, let responder = parent.firstResponder else { return }
        let preview = focusedDocumentPreview, offset = preview?.structure?.selectedJSONProperty
        let selection = surface.textView.selectedRange()
        let text = surface.textView.string, generation = surface.generation, format = surface.documentFormat
        let language = selectedSyntaxLanguage
        navigationChoice = Task { [weak self, weak parent, weak preview] in
            defer { self?.navigationChoice = nil }
            guard let self, let parent else { return }
            @MainActor func isCurrent() -> Bool {
                guard !Task.isCancelled && !closing && !documentWorking && window === parent && parent.isVisible
                    && parent.attachedSheet == nil && (parent.isKeyWindow || NSApp.keyWindow == nil)
                    && surface.generation == generation && selectedSyntaxLanguage == language
                    && surface.textView.isEditable && !surface.textView.hasMarkedText() else { return false }
                if let offset {
                    guard let preview else { return false }
                    return documentViewport?.preview === preview && preview.canNavigate
                        && preview.structure?.selectedJSONProperty == offset
                }
                return surface.textView.selectedRanges.count == 1 && surface.textView.selectedRange() == selection
            }
            let prepare = Task.detached(priority: .userInitiated) {
                if let offset { return try LocalJSONStructure.renameTarget(in: text, at: offset, allowsComments: language == .jsonc) }
                return try LocalJSONStructure.renameTarget(in: text, selecting: selection, allowsComments: language == .jsonc)
            }
            let target = try? await withTaskCancellationHandler { try await prepare.value } onCancel: { prepare.cancel() }
            guard isCurrent(), parent.isKeyWindow, parent.firstResponder === responder else { return }
            guard let target else {
                reportNavigation(offset == nil ? "Select a property name in a valid JSON draft." : "The selected property could not be checked.")
                return
            }
            let action = "Rename JSON Property"
            let updateReferences = target.referenceCount > 0 ? NSButton(
                checkboxWithTitle: target.referenceCount == 1 ? "Update 1 reference in this draft"
                    : "Update \(target.referenceCount.formatted()) references in this draft",
                target: nil, action: nil) : nil
            if let updateReferences {
                InterfaceMetrics.setFont(updateReferences, base: .systemFont(ofSize: NSFont.systemFontSize))
            }
            let sheet = NativeTextInputSheet(title: action, confirmTitle: "Rename",
                message: "Change the selected property name in this draft.", initial: target.name,
                fieldLabel: "Property name", additionalControl: updateReferences, validate: target.validationMessage)
            guard let name = await sheet.choose(in: parent), isCurrent() else { return }
            let includesReferences = updateReferences?.state == .on
            let makeEdit = Task.detached(priority: .userInitiated) { () throws -> (EditorIndentationReplacement, TextDocumentValue)? in
                try Task.checkCancellation()
                guard let planned = try target.edit(for: name, in: text, updatingReferences: includesReferences),
                      let range = Range(planned.range, in: text) else { return nil }
                let edited = try TextDocumentValue.edited(text.replacingCharacters(in: range, with: planned.text), format: format)
                let edit = EditorIndentationReplacement(range: planned.range, text: planned.text, selection: planned.selection)
                return (edit, edited)
            }
            let prepared = try? await withTaskCancellationHandler { try await makeEdit.value } onCancel: { makeEdit.cancel() }
            guard isCurrent() else { return }
            guard let (edit, value) = prepared, surface.textView.string.utf16.elementsEqual(text.utf16) else {
                reportNavigation("The new name could not be used in the current draft."); return
            }
            let undoAction = includesReferences ? "Rename JSON Property and References" : action
            if surface.applyTextReplacement(edit, expecting: value, action: undoAction) {
                parent.makeFirstResponder(surface.textView)
                reportNavigation(includesReferences ? "Renamed the property and updated its references." : "Renamed the property.")
            }
        }
    }

    var missingXMLClosingTag: EditorMarkupSyntax.MissingClosingTag? {
        guard !readOnlyPresentation else { return nil }
        return currentXMLTagOutline?.value.diagnostic?.xmlClosingTag
    }

    @objc func insertMissingXMLClosingTag(_ sender: Any?) {
        guard let tag = missingXMLClosingTag, surface.lineCommands.canPerform else { return }
        surface.lineCommands.perform(.insertXMLClosingTag(tag))
    }

    @objc func renameXMLElement(_ sender: Any?) {
        guard canRenameXMLElement, let rename = surface.selectedXMLTagRename, let parent = window else { return }
        let generation = surface.generation, selection = surface.textView.selectedRange()
        let action = "Rename XML Element"
        let message = rename.prefix.isEmpty ? "Change the opening and closing tags for this element."
            : "Change the opening and closing tags while keeping the \(rename.prefix) prefix."
        let sheet = NativeTextInputSheet(title: action, confirmTitle: "Rename", message: message,
            initial: rename.localName, fieldLabel: "Element name", validate: rename.validationMessage)
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let parent, let name = await sheet.choose(in: parent), let self,
                  !Task.isCancelled, !closing, !documentWorking, window === parent, parent.isVisible,
                  parent.attachedSheet == nil, parent.isKeyWindow || NSApp.keyWindow == nil else { return }
            let textView = surface.textView
            guard surface.generation == generation, selectedSyntaxLanguage == .xml, textView.isEditable,
                  !textView.hasMarkedText(), textView.selectedRanges.count == 1, textView.selectedRange() == selection else {
                reportNavigation("The text or selection changed. Try again.")
                return
            }
            let source = textView.string
            guard let edit = rename.replacement(for: name, in: source), let range = Range(edit.range, in: source),
                  let value = try? TextDocumentValue.edited(source.replacingCharacters(in: range, with: edit.text),
                                                            format: surface.documentFormat) else {
                reportNavigation("Traverse could not rename this element in the current draft.")
                return
            }
            if surface.applyTextReplacement(edit, expecting: value, action: action) { reportNavigation("Renamed both XML tags.") }
        }
    }

    var canShiftSubtitleTimings: Bool {
        EditorSubtitleSyntax.Format(selectedSyntaxLanguage) != nil && !readOnlyPresentation && !documentWorking
            && canChooseNavigationTarget && surface.lineCommands.canPerform && surface.textView.selectedRanges.count == 1
    }

    var canCopySubtitleFormat: Bool {
        EditorSubtitleSyntax.Format(selectedSyntaxLanguage) != nil && canChooseNavigationTarget
            && navigationSourceSelection(in: []) != nil
    }

    func updateSubtitleCopyCommand(_ item: NSMenuItem) {
        let format = EditorSubtitleSyntax.Format(selectedSyntaxLanguage)
        item.isHidden = format == nil
        if let format { item.title = "Copy as \(format.counterpart.title)" }
    }

    @objc func copyInOtherSubtitleFormat(_ sender: Any?) {
        guard canCopySubtitleFormat, let format = EditorSubtitleSyntax.Format(selectedSyntaxLanguage), let parent = window,
              let origin = navigationSourceSelection(in: []) else { return }
        let text = surface.textView.string, generation = surface.generation
        let board = navigationPasteboard, revision = board.changeCount
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let worker = Task.detached(priority: .userInitiated) { try EditorSubtitleSyntax.convert(text, from: format) }
            let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard let self, let parent, !Task.isCancelled, !closing, window === parent, parent.isVisible,
                  EditorSubtitleSyntax.Format(selectedSyntaxLanguage) == format && surface.generation == generation,
                  navigationSourceSelection(in: []) == origin else { return }
            switch result {
            case .success(let contents):
                let title = format.counterpart.title
                copyNavigationReference(contents, to: board, expectedRevision: revision, kind: "\(title) subtitles",
                    success: "Copied subtitles as \(title).")
            case .failure(let error):
                if let failure = error as? EditorSubtitleSyntax.ConversionFailure { reportNavigation(failure.message) }
            }
        }
    }

    @objc func shiftSubtitleTimings(_ sender: Any?) {
        guard canShiftSubtitleTimings, let kind = EditorSubtitleSyntax.Format(selectedSyntaxLanguage),
              let parent = window, parent.firstResponder === surface.textView else { return }
        let text = surface.textView.string, generation = surface.generation, format = surface.documentFormat
        let selection = surface.textView.selectedRange()
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let self, let parent else { return }
            let action = "Shift Subtitle Timings"
            let sheet = NativeTextInputSheet(title: action, confirmTitle: "Shift Timings",
                message: "Move the start and end of every cue in this draft by the same amount.",
                initial: "+250", fieldLabel: "Milliseconds") { amount in
                    EditorSubtitleSyntax.parseShift(amount) != nil ? nil : "Enter a nonzero shift from −86,400,000 to 86,400,000 milliseconds."
                }
            guard let input = await sheet.choose(in: parent), let amount = EditorSubtitleSyntax.parseShift(input)
            else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !closing && !documentWorking && window === parent && parent.isVisible
                    && parent.attachedSheet == nil && (parent.isKeyWindow || NSApp.keyWindow == nil)
                    && EditorSubtitleSyntax.Format(selectedSyntaxLanguage) == kind && surface.generation == generation
                    && surface.textView.isEditable && !surface.textView.hasMarkedText()
                    && surface.textView.selectedRanges.count == 1 && surface.textView.selectedRange() == selection
            }
            guard isCurrent() else { return }
            do {
                let (edit, value) = try await EditorBackgroundWork.run {
                let edit = try EditorSubtitleSyntax.shift(text, format: kind, by: amount, selecting: selection)
                let replacement = (text as NSString).replacingCharacters(in: edit.range, with: edit.text)
                let value = try TextDocumentValue.edited(replacement, format: format)
                return (edit, value)
            }
                guard isCurrent(), surface.textView.string.utf16.elementsEqual(text.utf16) else { return }
                if surface.applyTextReplacement(edit, expecting: value, action: action) {
                    parent.makeFirstResponder(surface.textView)
                    reportNavigation("Shifted all subtitle timings.")
                }
            } catch {
                guard isCurrent() else { return }
                reportNavigation((error as? EditorSubtitleSyntax.ShiftFailure)?.message ?? "The subtitle draft could not be updated.")
            }
        }
    }

    var canRenameTOMLKey: Bool {
        selectedSyntaxLanguage == .toml && !readOnlyPresentation && !documentWorking && canChooseNavigationTarget
            && surface.lineCommands.canPerform && surface.textView.selectedRanges.count == 1
    }

    @objc func renameTOMLKey(_ sender: Any?) {
        guard canRenameTOMLKey, let parent = window, parent.firstResponder === surface.textView else { return }
        let text = surface.textView.string, generation = surface.generation, format = surface.documentFormat
        let selection = surface.textView.selectedRange()
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let self, let parent else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !closing && !documentWorking && window === parent && parent.isVisible
                    && parent.attachedSheet == nil && (parent.isKeyWindow || NSApp.keyWindow == nil)
                    && selectedSyntaxLanguage == .toml && surface.generation == generation && surface.textView.isEditable
                    && !surface.textView.hasMarkedText() && surface.textView.selectedRanges.count == 1
                    && surface.textView.selectedRange() == selection
            }
            let prepare = Task.detached(priority: .userInitiated) { try EditorTOMLOutline.renameTarget(in: text, selection: selection) }
            let target = try? await withTaskCancellationHandler { try await prepare.value } onCancel: { prepare.cancel() }
            guard isCurrent(), parent.isKeyWindow, parent.firstResponder === surface.textView else { return }
            guard let target else {
                reportNavigation("Place the caret in one unambiguous TOML value key.")
                return
            }
            let action = "Rename TOML Key"
            let sheet = NativeTextInputSheet(title: action, confirmTitle: "Rename",
                message: "Change the selected key in this draft. Use quotes for a name containing spaces or dots.",
                initial: target.name, fieldLabel: "Key name", validate: target.validationMessage)
            guard let name = await sheet.choose(in: parent), isCurrent() else { return }
            let makeEdit = Task.detached(priority: .userInitiated) { () throws -> (EditorIndentationReplacement, TextDocumentValue)? in
                try Task.checkCancellation()
                guard let edit = target.replacement(for: name), let range = Range(edit.range, in: text) else { return nil }
                let value = try TextDocumentValue.edited(text.replacingCharacters(in: range, with: edit.text), format: format)
                return (edit, value)
            }
            let edit = try? await withTaskCancellationHandler { try await makeEdit.value } onCancel: { makeEdit.cancel() }
            guard isCurrent(), let (replacement, value) = edit, surface.textView.string.utf16.elementsEqual(text.utf16) else { return }
            if surface.applyTextReplacement(replacement, expecting: value, action: action) {
                parent.makeFirstResponder(surface.textView)
                reportNavigation("Renamed the TOML key.")
            }
        }
    }

    @objc func checkXMLTags(_ sender: Any?) {
        guard let outline = currentXMLTagOutline else { return }
        reportStructureCheck(outline, complete: "No unmatched XML tags found.",
                             partial: "Traverse could only check part of the XML tag structure.")
    }

    func reportStructureCheck(_ outline: NativeTextEditorSurface.OutlinePresentation,
                                      complete: String, partial: String) {
        if let diagnostic = outline.value.diagnostic {
            surface.presentDiagnostics([diagnostic], for: outline.generation)
            visitIssue(diagnostic, generation: outline.generation)
        } else {
            reportNavigation(outline.value.availability == .ready ? complete : partial)
        }
    }

    func canCheckDocumentSyntax(_ tag: Int) -> Bool {
        guard canChooseNavigationTarget, !surface.textView.hasMarkedText() else { return false }
        if let check = EditorToolchainSyntaxCheck(rawValue: tag) {
            if check == .javaScriptModule { return supportsJavaScriptModuleCheck }
            return check == selectedToolchainSyntaxCheck
        }
        if tag == 4 || tag == 5 { return selectedSyntaxLanguage == .xml }
        if tag == Self.json5CheckTag { return selectedSyntaxLanguage == .json5 }
        if tag == 7 { return documentPreviewFormat?.delimiter != nil }
        if tag == OutlineSyntaxCheck.yamlKeys.rawValue { return selectedSyntaxLanguage == .yaml }
        if let check = OutlineSyntaxCheck(rawValue: tag) { return currentStructureOutline(for: check.presentation.language) != nil }
        return (supportsJSONFormatting || selectedSyntaxLanguage == .jsonLines && tag == 0)
            && (tag != 2 || jsonSchemaSnapshot != nil)
            && (tag != 3 || surface.textView.selectedRanges.count == 1)
            && (tag != 6 || readReferencedJSONSchema != nil && !documentWorking)
    }

    @objc func checkDocumentSyntax(_ sender: NSMenuItem) { performSyntaxCheck(tag: sender.tag) }

    func performSyntaxCheck(tag: Int) {
        if let check = OutlineSyntaxCheck(rawValue: tag), check != .yamlKeys {
            let presentation = check.presentation
            guard let outline = currentStructureOutline(for: presentation.language) else { return }
            reportStructureCheck(outline, complete: presentation.complete, partial: presentation.partial)
            return
        }
        guard canCheckDocumentSyntax(tag), let parent = window else { return }
        if let check = EditorToolchainSyntaxCheck(rawValue: tag) {
            performToolchainCheck(check, in: parent)
            return
        }
        let syntax = selectedSyntaxLanguage
        let generation = surface.generation
        let text = surface.textView.string
        let checksPropertyList = tag == 5
        let checksXML = tag == 4 || checksPropertyList
        let checksYAMLKeys = tag == OutlineSyntaxCheck.yamlKeys.rawValue
        let checksJSON5 = tag == Self.json5CheckTag
        let draftEncoding = surface.documentFormat.encoding
        let delimiter = tag == 7 ? documentPreviewFormat?.delimiter : nil
        let choosesSchema = tag == 1
        let schemaDirectory = choosesSchema ? diskComparisonSource?()?.localURL?.deletingLastPathComponent() : nil
        let existingSchema = tag == 2 ? jsonSchemaSnapshot : nil
        let readReferenced = tag == 6 ? readReferencedJSONSchema : nil
        let records = syntax == .jsonLines
        let selectedBlock = tag == 3 ? surface.textView.selectedRange() : nil
        let maximumBytes = delimiter != nil || checksYAMLKeys ? EditorDocumentPreview.maximumBytes
            : checksXML ? EditorXMLCheck.maximumBytes : LocalJSONCheck.maximumBytes
        guard text.utf8.count <= maximumBytes else {
            reportNavigation(checksYAMLKeys ? "Check a YAML draft of 128 KiB or less."
                : delimiter.map { "Check a \($0.name) draft of 128 KiB or less." } ?? "Check a document of 1 MiB or less.")
            return
        }
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let parent else { return }
            var selectedSchema: URL?
            if choosesSchema {
                guard let url = await Self.chooseJSONSchema(in: parent, directory: schemaDirectory, prompt: "Check") else { return }
                selectedSchema = url
            }
            guard let self, !Task.isCancelled, !closing, window === parent, parent.isVisible else { return }
            @MainActor func isCurrent() -> Bool {
                if let selectedBlock {
                    guard parent.isKeyWindow, parent.firstResponder === surface.textView,
                          surface.textView.selectedRanges.count == 1,
                          surface.textView.selectedRange() == selectedBlock else { return false }
                }
                return surface.generation == generation && selectedSyntaxLanguage == syntax
                    && !surface.textView.hasMarkedText() && surface.textView.string.utf16.elementsEqual(text.utf16)
            }
            guard isCurrent() else { return }
            let checkName = delimiter?.name
                ?? (checksYAMLKeys ? "YAML block keys"
                    : checksPropertyList ? "property list" : checksXML ? "XML" : checksJSON5 ? "JSON5"
                    : records ? "JSON Lines" : selectedBlock != nil ? "JSON block" : "JSON")
            reportNavigation("Checking \(checkName)…")
            let file = selectedSchema
            let allowsComments = syntax == .jsonc
            let worker = Task.detached(priority: .userInitiated) { () throws -> (EditorDiagnosticCheck, EditorJSONSchemaSnapshot?) in
                if checksJSON5 { return (try .init(LocalJSONCheck.checkJSON5(text)), nil) }
                if checksYAMLKeys { return (try EditorYAMLBlockStructure.checkKeys(text), nil) }
                if let delimiter { return (try EditorDelimitedPreview.check(text, delimiter: delimiter), nil) }
                if checksXML { return (try EditorXMLCheck.check(text, propertyList: checksPropertyList, encoding: draftEncoding), nil) }
                if let selectedBlock {
                    return (try EditorJSONFormatting.checkEnclosingBlock(in: text, selection: selectedBlock,
                        allowsComments: allowsComments), nil)
                }
                let schema: EditorJSONSchemaSnapshot?
                if let existingSchema { schema = existingSchema }
                else if let file {
                    switch try LocalJSONCheck.readSchema(file) {
                    case .loaded(let text): schema = .init(text: text, fileName: file.lastPathComponent)
                    case .unavailable(let message): return (.unavailable(message), nil)
                    }
                } else if let readReferenced {
                    switch try await readReferenced(text, allowsComments) {
                    case .loaded(let text, let fileName): schema = .init(text: text, fileName: fileName)
                    case .unavailable(let message): return (.unavailable(message), nil)
                    }
                } else { schema = nil }
                if let schema {
                    return (try .init(LocalJSONCheck.check(text, allowsComments: allowsComments,
                        preparedSchema: schema.preparation())), schema)
                }
                let check = try (records ? LocalJSONCheck.checkJSONLines(text) : LocalJSONCheck.check(text, allowsComments: allowsComments))
                return (.init(check), nil)
            }
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled, !closing, window === parent, parent.isVisible else { return }
            guard isCurrent() else {
                let message = selectedBlock == nil ? "The text or language changed. Run the check again."
                    : "The text, language or selection changed. Run the check again."
                reportNavigation(message)
                return
            }
            switch result {
            case .failure:
                reportNavigation("The \(checkName) check stopped.")
            case .success((.unavailable(let message), _)):
                reportNavigation(message)
            case .success((.checked(let issues, let more), let schema)):
                if let schema { jsonSchemaSnapshot = schema }
                if checksXML {
                    surface.presentDiagnostics(issues, for: generation)
                    if let first = issues.first { visitIssue(first, generation: generation) }
                    else { reportNavigation(checksPropertyList ? "Property list check found no issues." : "XML syntax check found no issues.") }
                    return
                }
                if selectedBlock != nil {
                    guard let first = issues.first else { reportNavigation("This JSON block has no syntax issues."); return }
                    surface.presentDiagnostics(issues, hasMore: more, for: generation)
                    visitIssue(first, generation: generation)
                    return
                }
                surface.presentDiagnostics(issues, hasMore: more, for: generation)
                await showSyntaxIssues(surface.visibleDiagnostics, title: checksYAMLKeys ? "YAML Block Key Check" : "\(checkName) Check",
                                       usedSchema: schema != nil, in: parent, generation: generation, isCurrent: isCurrent)
            }
        }
    }

    var selectedToolchainSyntaxCheck: EditorToolchainSyntaxCheck? {
        let edition = AppFeatureAvailability.policy.edition
        guard edition == .preview || edition == .development else { return nil }
        if selectedSyntaxLanguage == .shell {
            return .shellParser(filename: openSearchName, text: surface.textView.string)
        }
        if let language = selectedSyntaxLanguage, language == .javascript || language == .typescript {
            return .scriptParser(for: language, filename: openSearchName)
        }
        return EditorToolchainSyntaxCheck.allCases.first { $0.language == selectedSyntaxLanguage }
    }

    var supportsJavaScriptModuleCheck: Bool {
        let edition = AppFeatureAvailability.policy.edition
        return (edition == .preview || edition == .development) && selectedSyntaxLanguage == .javascript
            && ["js", "mjs", ""].contains((openSearchName as NSString).pathExtension.lowercased())
    }

    var offersClangStandard: Bool { selectedToolchainSyntaxCheck?.tool.defaultClangStandard != nil }

    enum ToolchainModeChoice { case clangStandard, pythonGrammar, swiftLanguageMode, nodeExecutable }

    @objc func checkWithClangStandard(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let check = selectedToolchainSyntaxCheck, let window else { return }
        performToolchainCheck(check, in: window, choosing: .clangStandard)
    }

    @objc func checkWithPythonGrammar(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let window else { return }
        performToolchainCheck(.python, in: window, choosing: .pythonGrammar)
    }

    @objc func checkWithSwiftLanguageMode(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let window else { return }
        performToolchainCheck(.swift, in: window, choosing: .swiftLanguageMode)
    }

    @objc func checkAsJavaScriptModule(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let window else { return }
        performToolchainCheck(.javaScriptModule, in: window)
    }

    func performToolchainCheck(_ check: EditorToolchainSyntaxCheck, in parent: NSWindow, choosing: ToolchainModeChoice? = nil) {
        let text = surface.textView.string
        let generation = surface.generation
        let choice: ToolchainModeChoice? = check.tool.requiresSelectedNode ? .nodeExecutable : choosing
        if choice == nil { reportNavigation(check.progress) }
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            @MainActor func isCurrent(_ editor: NativeTextEditorWindow, _ parent: NSWindow) -> Bool {
                !Task.isCancelled && !editor.closing && editor.window === parent && parent.isVisible && editor.surface.generation == generation
                    && (check == .javaScriptModule ? editor.supportsJavaScriptModuleCheck : editor.selectedToolchainSyntaxCheck == check)
                    && !editor.surface.textView.hasMarkedText()
                    && editor.surface.textView.string.utf16.elementsEqual(text.utf16)
            }
            var standard: LocalEditorSyntaxTool.ClangStandard?
            var grammar: LocalEditorSyntaxTool.PythonGrammar?
            var swiftMode: LocalEditorSyntaxTool.SwiftLanguageMode?
            var node: FolderAccessLease?
            switch choice {
            case .clangStandard:
                guard let parent, let editor = self, isCurrent(editor, parent), let preferred = check.tool.defaultClangStandard else { return }
                let standards = check.tool.clangStandards
                let options = standards.map { mode in
                    NativeChoiceSheet<LocalEditorSyntaxTool.ClangStandard>.Row(title: mode.title,
                        detail: mode == preferred ? "Default for \(check.language.title)" : "", value: mode)
                }
                let sheet = NativeChoiceSheet(title: "Clang Language Standard", heading: "Check This Draft",
                    confirm: "Check", rows: options, initialSelection: standards.firstIndex(of: preferred) ?? 0,
                    note: "Uses the installed Apple compiler to check the draft without loading project headers.")
                guard let chosen = await sheet.choose(in: parent), isCurrent(editor, parent), parent.attachedSheet == nil else { return }
                standard = chosen
                editor.reportNavigation("Checking with Clang in \(chosen.title) mode…")
            case .pythonGrammar:
                guard let parent, let editor = self, isCurrent(editor, parent) else { return }
                let grammars = LocalEditorSyntaxTool.PythonGrammar.allCases
                let rows = grammars.map { NativeChoiceSheet<LocalEditorSyntaxTool.PythonGrammar>.Row(title: $0.title, detail: "", value: $0) }
                let sheet = NativeChoiceSheet(title: "Python Grammar Version", heading: "Check This Draft", confirm: "Check", rows: rows,
                    initialSelection: grammars.firstIndex(of: .python39) ?? 0,
                    note: "Uses the installed Apple Python’s best-effort grammar mode. Newer versions need a compatible tool.")
                guard let chosen = await sheet.choose(in: parent), isCurrent(editor, parent), parent.attachedSheet == nil else { return }
                grammar = chosen
                editor.reportNavigation("Checking the \(chosen.title) grammar…")
            case .swiftLanguageMode:
                guard let parent, let editor = self, isCurrent(editor, parent) else { return }
                let modes = LocalEditorSyntaxTool.SwiftLanguageMode.allCases
                let rows = modes.map { NativeChoiceSheet<LocalEditorSyntaxTool.SwiftLanguageMode>.Row(title: $0.title, detail: "", value: $0) }
                let sheet = NativeChoiceSheet(title: "Swift Language Mode", heading: "Check This Draft", confirm: "Check", rows: rows,
                    initialSelection: modes.firstIndex(of: .swift6) ?? 0,
                    note: "The installed Apple compiler parses the draft in the selected language mode.")
                guard let chosen = await sheet.choose(in: parent), isCurrent(editor, parent), parent.attachedSheet == nil else { return }
                swiftMode = chosen
                editor.reportNavigation("Parsing the draft in \(chosen.title) mode…")
            case .nodeExecutable:
                guard let parent, let editor = self, isCurrent(editor, parent) else { return }
                let picker = NSOpenPanel()
                picker.title = "Choose Node.js"
                picker.prompt = "Choose Node.js"
                picker.message = "Select the Node.js 24 executable you trust to check this draft’s module syntax."
                picker.canChooseFiles = true
                picker.canChooseDirectories = false
                picker.allowsMultipleSelection = false
                picker.resolvesAliases = false
                picker.canDownloadUbiquitousContents = false
                picker.canResolveUbiquitousConflicts = false
                let answer = await withTaskCancellationHandler {
                    await picker.beginSheetModal(for: parent)
                } onCancel: {
                    Task { @MainActor in picker.cancel(nil) }
                }
                guard answer == .OK, let executable = picker.url, isCurrent(editor, parent), parent.attachedSheet == nil else { return }
                guard !KnownCloudLocation.contains(executable),
                      let access = try? await FolderAccessLease.acquireWithoutMaterializing(executable) else {
                    if isCurrent(editor, parent) { editor.reportNavigation(check.missingTool) }
                    return
                }
                guard isCurrent(editor, parent), parent.attachedSheet == nil else { return }
                node = access
                editor.reportNavigation(check.progress)
            case nil: break
            }
            let report = await check.tool.check(text, clangStandard: standard, pythonGrammar: grammar, swiftLanguageMode: swiftMode,
                                                selectedNode: node?.url, retaining: node)
            guard let self, let parent, !Task.isCancelled, !closing, window === parent, parent.isVisible else { return }
            guard isCurrent(self, parent) else { reportNavigation("The text or language changed. Run the check again."); return }
            switch report {
            case .unavailable:
                reportNavigation(check.missingTool)
            case .unsupportedPythonGrammar:
                if let grammar { reportNavigation("The installed Apple Python can’t check the \(grammar.title) grammar.") }
            case .unsupportedSwiftLanguageMode:
                if let swiftMode { reportNavigation("The installed Apple compiler doesn’t support \(swiftMode.title) mode.") }
            case .busy: reportNavigation("Another syntax check is running. Try again when it finishes.")
            case .tooLarge: reportNavigation("This syntax check supports drafts up to 256 KiB.")
            case .stopped: reportNavigation("The syntax check stopped.")
            case .incomplete: reportNavigation("The installed tool could only check part of this draft.")
            case .unlocatedTypeScriptIssue(let message):
                surface.presentDiagnostics([], for: generation)
                reportNavigation(message)
            case .checked(let issues, let version, let more):
                let lines = EditorLineIndex(text)
                let diagnostics = issues.compactMap { check.diagnostic($0, in: text, lines: lines) }
                guard diagnostics.count == issues.count else {
                    reportNavigation("The syntax tool reported a location outside this draft.")
                    return
                }
                surface.presentDiagnostics(diagnostics, hasMore: more, for: generation)
                let title = check.reportTitle(version: version, standard: standard, pythonGrammar: grammar, swiftLanguageMode: swiftMode)
                if diagnostics.isEmpty {
                    reportNavigation("\(title) found no syntax issues.")
                    return
                }
                var fixes: [Int: EditorIndentationReplacement] = [:]
                if canApplyCompilerFix {
                    for (index, issue) in issues.enumerated() {
                        if let fix = issue.fix { fixes[index] = check.replacement(for: fix, in: text, lines: lines) }
                    }
                }
                if fixes.isEmpty {
                    await showSyntaxIssues(surface.visibleDiagnostics, title: title, usedSchema: false,
                        in: parent, generation: generation, isCurrent: { isCurrent(self, parent) })
                } else {
                    await showCompilerFixes(fixes, issues: diagnostics, draft: text, title: title, in: parent,
                                            generation: generation, isCurrent: { isCurrent(self, parent) })
                }
            }
        }
    }

    var canApplyCompilerFix: Bool {
        !closing && !readOnlyPresentation && !documentWorking && surface.textView.isEditable
    }

    enum CompilerIssueChoice: Sendable { case visit(Int), apply(Int) }

    func showCompilerFixes(_ fixes: [Int: EditorIndentationReplacement], issues: [EditorDiagnostic], draft: String,
                                   title: String, in parent: NSWindow, generation: UUID, isCurrent: @MainActor () -> Bool) async {
        let rows = issues.enumerated().map { index, issue -> NativeChoiceSheet<CompilerIssueChoice>.Row in
            let location = "Line \(issue.line.formatted()), column \(issue.column.formatted())"
            guard let edit = fixes[index] else { return .init(title: issue.message, detail: location, value: .visit(index)) }
            let original = (draft as NSString).substring(with: edit.range)
            let change: String
            if original.isEmpty { change = "Insert “\(edit.text)”" }
            else if edit.text.isEmpty { change = "Remove “\(original)”" }
            else { change = "Replace “\(original)” with “\(edit.text)”" }
            return .init(title: issue.message, detail: "\(location) · \(change)", value: .visit(index))
        }
        let apply = NativeChoiceSheet<CompilerIssueChoice>.Button(title: "Apply Fix", identifier: "editor-apply-compiler-fix",
            admits: { value in
                guard case .visit(let index) = value else { return false }
                return fixes[index] != nil
            }) { value, _ in
                if case .visit(let index) = value { return .apply(index) }
                return value
            }
        let sheet = NativeChoiceSheet(title: title, heading: issueCount(issues, more: false), rows: rows,
            primary: .init(title: "Go to Issue") { value, _ in value }, alternate: apply,
            note: fixes.count > 1 ? "Apply one fix, then run the check again." : nil,
            size: .init(width: 565, height: 345), fitsShortList: issues.count <= 2)
        guard let choice = await sheet.choose(in: parent), !Task.isCancelled, !closing, window === parent, isCurrent() else { return }
        let index: Int
        switch choice {
        case .visit(let selected):
            visitIssue(issues[selected], generation: generation)
            return
        case .apply(let selected): index = selected
        }
        guard canApplyCompilerFix, let edit = fixes[index], let range = Range(edit.range, in: draft),
              let value = try? TextDocumentValue.edited(draft.replacingCharacters(in: range, with: edit.text), format: surface.documentFormat),
              parent.makeFirstResponder(surface.textView), surface.applyTextReplacement(edit, expecting: value, action: "Apply Compiler Fix")
        else { reportNavigation("The compiler fix can’t be applied to this draft."); return }
        reportNavigation("Applied the compiler fix.")
    }

    func showSyntaxIssues(_ presentation: EditorDiagnostics, title: String, usedSchema: Bool,
                                  in parent: NSWindow, generation: UUID, isCurrent: @MainActor () -> Bool) async {
        guard !presentation.issues.isEmpty else {
            reportNavigation(usedSchema ? "JSON matches the selected schema." : "\(title) found no issues.")
            return
        }
        if presentation.issues.count == 1, !presentation.hasMore, let issue = presentation.issues.first {
            visitIssue(issue, generation: generation)
            return
        }
        let count = issueCount(presentation.issues, more: presentation.hasMore)
        reportNavigation("\(title) found \(count).")
        let sheet = makeIssueSheet(title: title, count: count, issues: presentation.issues)
        let clipboard = navigationPasteboard, revision = clipboard.changeCount
        guard let choice = await sheet.choose(in: parent), !Task.isCancelled, !closing, window === parent, isCurrent(),
              surface.visibleDiagnostics == presentation else { return }
        deliverIssueChoice(choice, generation: generation, clipboard: clipboard, revision: revision)
    }

    func issueCount(_ issues: [EditorDiagnostic], more: Bool) -> String {
        more ? "\(issues.count.formatted())+ issues" : issues.count == 1 ? "1 issue" : "\(issues.count.formatted()) issues"
    }

    enum IssueChoice: Sendable {
        case goTo(EditorDiagnostic), copy(EditorDiagnostic)
    }

    func makeIssueSheet(title: String, count: String, issues: [EditorDiagnostic],
                                initialSelection: Int = 0) -> NativeChoiceSheet<IssueChoice> {
        NativeChoiceSheet(title: title, heading: "\(title) · \(count)", rows: issues.map {
            .init(title: $0.message, detail: "Line \($0.line.formatted()), column \($0.column.formatted())", value: .goTo($0))
        }, primary: .init(title: "Go to Issue") { value, _ in value },
           alternate: .init(title: "Copy Issue", identifier: "editor-copy-issue") { value, _ in
               if case .goTo(let issue) = value { return .copy(issue) }
               return value
           },
           initialSelection: initialSelection, size: .init(width: 480, height: 245), fitsShortList: (1...2).contains(issues.count))
    }

    func deliverIssueChoice(_ choice: IssueChoice, generation: UUID, clipboard: NSPasteboard, revision: Int) {
        guard surface.generation == generation else { return }
        switch choice {
        case .goTo(let issue): visitIssue(issue, generation: generation)
        case .copy(let issue):
            let message = issue.message.split(whereSeparator: \.isNewline).joined(separator: " ")
            copyNavigationReference("Line \(issue.line), column \(issue.column) — \(message)", to: clipboard,
                expectedRevision: revision, kind: "issue", success: "Copied the issue.")
        }
    }

    @objc func performFind(_ sender: NSMenuItem) {
        guard window?.isKeyWindow == true, window?.isVisible == true, !closing, window?.attachedSheet == nil,
              let action = NSTextFinder.Action(rawValue: sender.tag) else { return }
        if let preview = focusedDocumentPreview {
            preview.performFind(action, sender: sender)
            return
        }
        surface.find.perform(action)
    }

    var focusedDocumentPreview: EditorDocumentPreviewPane? {
        guard let preview = documentViewport?.preview, preview.ownsFocus(window?.firstResponder) else { return nil }
        return preview
    }
    var canFormatJSONAndSave: Bool {
        !closing && supportsJSONFormatting && saveButton.isEnabled && onSave != nil
            && surface.lineCommands.canPrepareFormatForSave
    }

    var canFormatToolchainDraft: Bool {
        selectedToolchainSyntaxCheck?.formatter != nil && canChooseNavigationTarget && canApplyCompilerFix
            && !surface.textView.hasMarkedText()
    }

}
