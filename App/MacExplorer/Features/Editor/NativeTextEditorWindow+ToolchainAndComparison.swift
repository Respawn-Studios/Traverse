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
    var canFormatToolchainSelection: Bool {
        canFormatToolchainDraft && surface.textView.selectedRanges.count == 1 && surface.textView.selectedRange().length > 0
    }

    @objc func formatToolchainDraft(_ sender: Any?) { formatToolchain(onlySelection: false) }

    @objc func formatToolchainSelection(_ sender: Any?) {
        guard canFormatToolchainSelection else { return }
        formatToolchain(onlySelection: true)
    }

    func formatToolchain(onlySelection: Bool) {
        guard canFormatToolchainDraft, let check = selectedToolchainSyntaxCheck, let formatter = check.formatter, let parent = window
        else { return }
        let draft = surface.textView.string, generation = surface.generation, format = surface.documentFormat
        let indentation = surface.indentationPreferences
        let language = check.language.title
        guard draft.utf8.count <= LocalEditorSyntaxTool.maximumBytes else {
            reportNavigation("\(language) formatting supports drafts up to 256 KiB.")
            return
        }
        let originalSelection = onlySelection ? surface.textView.selectedRange() : nil
        let selection = originalSelection.flatMap { EditorToolchainFormatSelection($0, in: draft) }
        guard !onlySelection || selection != nil else { reportNavigation("Select a line with text to format."); return }
        let action = onlySelection ? check.formatSelectionTitle : check.formatTitle
        reportNavigation(onlySelection ? "Formatting selected \(language) lines…" : "Formatting \(language)…")
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let reply = await formatter.format(draft, tabWidth: indentation.columns, insertingTabs: indentation.insertion == .tabs,
                selection: selection?.bytes)
            guard let self, let parent, !Task.isCancelled, window === parent, parent.isKeyWindow, parent.isVisible,
                  selectedToolchainSyntaxCheck == check, canApplyCompilerFix, !surface.textView.hasMarkedText(),
                  surface.generation == generation, surface.documentFormat == format,
                  surface.indentationPreferences == indentation, surface.textView.string.utf16.elementsEqual(draft.utf16)
            else { return }
            if let originalSelection, parent.firstResponder !== surface.textView || parent.attachedSheet != nil
                || surface.textView.selectedRanges.count != 1 || surface.textView.selectedRange() != originalSelection { return }
            switch reply {
            case .unavailable: reportNavigation("The \(check.formatterName) isn’t available on this Mac.")
            case .busy: reportNavigation("Another draft tool is running. Try again when it finishes.")
            case .tooLarge: reportNavigation("\(language) formatting supports drafts up to 256 KiB.")
            case .invalidSyntax: reportNavigation("The \(language) draft has a syntax issue. Choose \(check.title) to find it.")
            case .outsideSelection: reportNavigation("The formatter needs more context. Select adjacent lines or format the draft.")
            case .stopped: reportNavigation("\(language) formatting stopped.")
            case .incomplete: reportNavigation("The formatter couldn’t finish this \(language) draft.")
            case .formatted(let text):
                guard !draft.utf16.elementsEqual(text.utf16) else {
                    reportNavigation(onlySelection ? "The selected lines are already formatted." : "The \(language) draft is already formatted.")
                    return
                }
                let edit: EditorIndentationReplacement
                if let selection {
                    guard let replacement = selection.replacement(in: text, originalLength: draft.utf16.count) else {
                        reportNavigation("The formatted text can’t be applied to these lines.")
                        return
                    }
                    edit = replacement
                } else {
                    let oldLines = EditorLineIndex(draft), newLines = EditorLineIndex(text)
                    let oldSelection = surface.textView.selectedRange()
                    func position(_ offset: Int) -> Int {
                        guard let point = oldLines.location(at: offset) else { return newLines.length }
                        let line = min(point.line, newLines.starts.count)
                        let start = newLines.starts[line - 1], end = newLines.start(ofLine: line + 1).map { $0 - 1 } ?? newLines.length
                        let column = min(point.column, end - start + 1)
                        return newLines.offset(at: .init(line: line, column: column)) ?? start
                    }
                    let start = position(oldSelection.location), end = position(NSMaxRange(oldSelection))
                    edit = .init(range: .init(location: 0, length: oldLines.length), text: text,
                        selection: .init(location: start, length: max(0, end - start)))
                }
                guard let value = try? TextDocumentValue.edited(text, format: format),
                      parent.makeFirstResponder(surface.textView), surface.applyTextReplacement(edit, expecting: value, action: action)
                else { reportNavigation("The formatted text can’t be applied to this draft."); return }
                reportNavigation(onlySelection ? "Formatted the selected lines." : "Formatted the \(language) draft.")
            }
        }
    }

    @objc func formatJSONAndSave(_ sender: Any?) {
        guard canFormatJSONAndSave else { return }
        let progress = "Formatting JSON before Save…"
        reportNavigation(progress)
        surface.lineCommands.prepareJSONForSave(allowsComments: selectedSyntaxLanguage == .jsonc) { [weak self] formatted in
            guard let self else { return }
            if formatted, !closing, window?.isKeyWindow == true, saveButton.isEnabled {
                saveDocument(nil)
            } else if navigationStatus == progress {
                reportNavigation("Format and Save stopped. Your draft is still here.")
            }
        }
    }
    @objc func saveDocument(_ sender: Any?) { if !closing && window?.isKeyWindow == true && saveButton.isEnabled { onSave?() } }
    @objc func saveDocumentAs(_ sender: Any?) { if !closing && window?.isKeyWindow == true && saveAsButton.isEnabled { onSaveAs?() } }
    @objc func saveTextCopy(_ sender: Any?) { if !closing && window?.isKeyWindow == true && !textCopyButton.isHidden && textCopyButton.isEnabled { onTextCopy?() } }
    @objc func publishICloudCopy(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canPublishCloudCopy, canPublishICloudDraft?() != false { onPublishICloudCopy?() }
    }
    @objc func reviewICloudCopies(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canReviewCloudCopies { onReviewICloudCopies?() }
    }
    @objc func publishGoogleDriveCopy(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canPublishCloudCopy { onPublishGoogleDriveCopy?() }
    }
    @objc func publishConnectedDraft(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canPublishCloudCopy, canPublishConnectedDraft?() == true { onPublishConnectedDraft?() }
    }
    @objc func saveDropboxChanges(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canPublishCloudCopy, canSaveDropboxChanges?() == true { onSaveDropboxChanges?() }
    }
    @objc func saveConnectedOriginal(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canPublishCloudCopy, canSaveConnectedOriginal?() == true { onSaveConnectedOriginal?() }
    }
    @objc func reviewGoogleDriveCopies(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canReviewCloudCopies { onReviewGoogleDriveCopies?() }
    }
    @objc func showTextCopyResults(_ sender: Any?) {
        guard !closing, window?.isKeyWindow == true, !textCopyResultsButton.isHidden, textCopyResultsButton.isEnabled else { return }
        guard copyResults.count > 1 else { onTextCopyResults?(copyResults.first?.id); return }
        let menu = NSMenu()
        for result in copyResults {
            let item = NSMenuItem(title: result.title, action: #selector(showExactTextCopyResult(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = result.id.uuidString; menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: .init(x: 0, y: textCopyResultsButton.bounds.height), in: textCopyResultsButton)
    }
    @objc func showExactTextCopyResult(_ sender: NSMenuItem) {
        guard !closing, window?.isKeyWindow == true, textCopyResultsButton.isEnabled,
              let raw = sender.representedObject as? String, let record = UUID(uuidString: raw),
              copyResults.contains(where: { $0.id == record }) else { return }
        onTextCopyResults?(record)
    }
    @objc func reloadDocument(_ sender: Any?) { if !closing && window?.isKeyWindow == true && reloadButton.isEnabled { onReload?() } }
    @objc func reviewBeforeSave(_ sender: Any?) {
        if !closing && window?.isKeyWindow == true && beforeSaveButton.isEnabled { onRefusedVersion?(.before) }
    }
    @objc func reviewEditedSave(_ sender: Any?) {
        if !closing && window?.isKeyWindow == true && editedSaveButton.isEnabled { onRefusedVersion?(.edited) }
    }
    @objc func reviewVersions(_ sender: Any?) { if !closing && window?.isKeyWindow == true && recoveryButton.isEnabled { onRecovery?() } }
    @objc func stopDocumentWork(_ sender: Any?) { if !closing && window?.isKeyWindow == true && stopButton.isEnabled { onStop?() } }
    @objc func showGitLineCommit(_ sender: Any?) { gitLineReview?.lookUp() }
    @objc func stopGitLineCommit(_ sender: Any?) { gitLineReview?.stop() }
    @objc func findInSelection(_ sender: Any?) { surface.find.findInSelection() }
    @objc func selectNextOccurrence(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender) else { return }
        if surface.selectNextOccurrence() == nil {
            reportNavigation("No additional occurrence to select.")
        }
    }

    @objc func selectAllOccurrences(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender) else { return }
        guard let count = surface.selectAllOccurrences() else {
            reportNavigation("No matching occurrences to select.")
            return
        }
        if count > 1 {
            reportNavigation("Selected \(count.formatted()) occurrences.")
        } else {
            reportNavigation("Only one occurrence in this file.")
        }
    }

    @objc func removeLastOccurrence(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender) else { return }
        _ = surface.removeLastOccurrence()
    }

    @objc func selectCodeNamesInScope(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender) else { return }
        surface.lineCommands.perform(.selectCodeNamesInScope)
    }

    @objc func replaceSelectedOccurrences(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window, let selection = surface.occurrenceSelection,
              let first = selection.ranges.first else { return }
        let text = surface.textView.string, format = surface.documentFormat
        let sheet = NativeTextInputSheet(title: "Replace Selected Occurrences", confirmTitle: "Replace",
            message: "Replace \(selection.ranges.count.formatted()) selected occurrences in this draft.",
            initial: (text as NSString).substring(with: first), fieldLabel: "Replacement",
            hint: "Leave empty to remove the selected text.") { value in
                if value.rangeOfCharacter(from: .newlines) != nil { return "Enter a single-line replacement." }
                return value.utf8.count > TextDocumentValue.maximumBytes ? "The replacement is too large." : nil
            }
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let self, let parent else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !closing && !documentWorking && window === parent && parent.isVisible
                    && parent.attachedSheet == nil && (parent.isKeyWindow || NSApp.keyWindow == nil)
                    && surface.occurrenceSelection == selection && surface.textView.isEditable && !surface.textView.hasMarkedText()
            }
            guard let replacement = await sheet.choose(in: parent), isCurrent() else { return }
            let result = await EditorBackgroundWork.run {
                let matches = EditorFindMatches(text: text, query: "", options: .init(matchesCase: true),
                    ranges: selection.ranges, isComplete: true)
                return EditorFindPlan.replace(matches, with: replacement, format: format, cancelled: { Task.isCancelled })
            }
            guard isCurrent() else { return }
            switch result {
            case .replace(let plan):
                if parent.makeFirstResponder(surface.textView), surface.applyOccurrenceReplacement(plan, matching: selection) {
                    reportNavigation("Replaced \(plan.count.formatted()) occurrences.")
                }
            case .unchanged:
                break
            case .refused(.documentTooLarge), .invalidText(.tooLarge):
                reportNavigation("The replacements would exceed the editor’s draft size limit.")
            case .refused, .invalidText:
                reportNavigation("The replacement could not be applied to the current draft.")
            }
        }
    }

    @objc func previewFindReplacements(_ sender: Any?) { surface.find.previewReplacements() }

    @objc func findInCurrentScope(_ sender: NSMenuItem) {
        if validateUserInterfaceItem(sender) { surface.find.findInCurrentScope() }
    }

    @objc func replaceOccurrencesInFile(_ sender: NSMenuItem) {
        guard canChooseNavigationTarget, let seed = surface.occurrenceSeed() else { return }
        surface.find.replaceOccurrences(of: seed.query, wholeWord: seed.wholeWord)
    }
    @objc func showGoToLine(_ sender: Any?) {
        guard !closing, let window else { return }
        lineNavigation.present(in: window, surface: surface) { [weak self] in
            self?.reportNavigation("The text changed. Open Go to Line again.")
        }
    }
    @objc func goToMatchingBracket(_ sender: Any?) {
        if selectedSyntaxLanguage == .xml {
            guard canChooseNavigationTarget, let counterpart = surface.matchingTagOffset else { return }
            surface.goToTextOffset(counterpart, generation: surface.generation)
        } else {
            navigateBrackets(.matching)
        }
    }
    @objc func selectInsideBrackets(_ sender: Any?) { navigateBrackets(.enclosing) }
    @objc func goToVisibleScope(_ sender: Any?) {
        if (sender as? NSButton) === scrollContextButton, canChooseVisibleScope,
           NSApp.currentEvent?.modifierFlags.contains(.option) == true {
            chooseVisibleScope(sender)
        } else {
            surface.goToVisibleScope()
        }
    }

    var canChooseVisibleScope: Bool {
        !closing && navigationChoice == nil && window?.isKeyWindow == true && window?.attachedSheet == nil
            && surface.canGoToLine && surface.textView.selectedRanges.count == 1 && (surface.scrollContext?.scopes.count ?? 0) > 1
    }

    @objc func chooseVisibleScope(_ sender: Any?) {
        guard canChooseVisibleScope, let parent = window, let context = surface.scrollContext else { return }
        let sheet = NativeChoiceSheet<EditorDocumentOutline.Entry>(title: "Visible Scopes", heading: "Scopes at the Top of the Editor",
            confirm: "Go to Scope", rows: context.scopes.map {
                .init(title: $0.title, detail: "Line \($0.line.formatted())", value: $0)
            }, initialSelection: context.scopes.count - 1)
        chooseNavigationTarget(in: parent, using: sheet, generation: context.generation) { [weak self] entry in
            guard let self, let latest = surface.scrollContext,
                  latest.generation == context.generation, latest.scopes == context.scopes else { return }
            surface.goToTextOffset(entry.offset, generation: context.generation)
        }
    }
    @objc func visitOutlineItem(_ sender: NSMenuItem) {
        guard canChooseNavigationTarget, let direction = EditorJumpDirection(rawValue: sender.tag),
              let entry = surface.adjacentOutlineEntry(toward: direction) else { return }
        surface.goToTextOffset(entry.offset, generation: surface.generation)
    }
    @objc func goToEnclosingScope(_ sender: NSMenuItem) {
        guard canChooseNavigationTarget, let entry = surface.enclosingOutlineEntry else { return }
        surface.goToTextOffset(entry.offset, generation: surface.generation)
    }

    @objc func goToTaskComment(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window else { return }
        guard let comments = surface.currentTaskComments else {
            reportNavigation("Task comments are unavailable for this draft."); return
        }
        guard let first = comments.entries.first else {
            reportNavigation("No TODO or FIXME comments in this file."); return
        }
        let generation = surface.generation
        if comments.entries.count == 1 {
            surface.goToTextOffset(first.range.location, generation: generation)
            return
        }
        let rows = comments.entries.map { entry in
            NativeChoiceSheet<EditorTaskComments.Entry>.Row(title: entry.marker + " · Line " + entry.line.formatted(),
                detail: entry.excerpt, value: entry)
        }
        let caret = surface.textView.selectedRange().location
        let selected = comments.entries.firstIndex { $0.range.location >= caret } ?? 0
        let note = comments.hasMore ? "Showing the first \(comments.entries.count.formatted()) task comments." : nil
        let sheet = NativeChoiceSheet(title: "Task Comments", heading: "Task Comments in This File", confirm: "Go to Comment",
            rows: rows, initialSelection: selected, note: note)
        chooseNavigationTarget(in: parent, using: sheet, generation: generation) { [weak self] entry in
            self?.surface.goToTextOffset(entry.range.location, generation: generation)
        }
    }
    @objc func goToLastEdit(_ sender: NSMenuItem) {
        if validateUserInterfaceItem(sender) { surface.goToLastEdit() }
    }

    @objc func toggleLineBookmark(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let line = surface.bookmarkCaretLine else { return }
        let wasBookmarked = surface.hasBookmark(on: line)
        let changed = surface.toggleBookmarkAtCaret()
        reportNavigation(changed ? (wasBookmarked ? "Bookmark removed." : "Bookmark added.")
            : "This editor can hold up to \(EditorLineBookmarks.maximumCount) bookmarks.")
    }

    @objc func visitLineBookmark(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let direction = EditorJumpDirection(rawValue: sender.tag),
              let line = surface.bookmarkLine(toward: direction) else { return }
        surface.goToLine(line, generation: surface.generation)
    }

    @objc func chooseLineBookmark(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window, let index = surface.lineIndex else { return }
        let text = surface.textView.string as NSString, generation = surface.generation
        let lines = surface.bookmarkedLines
        let rows = lines.map { line -> NativeChoiceSheet<Int>.Row in
            let excerpt = index.start(ofLine: line).flatMap {
                EditorFindPlan.excerpt(for: .init(location: $0, length: 0), in: text, lines: index)?.text
            }
            return .init(title: "Line \(line.formatted())", detail: excerpt ?? "", value: line)
        }
        let selected = surface.bookmarkCaretLine.flatMap { lines.firstIndex(of: $0) } ?? 0
        let sheet = NativeChoiceSheet<Int>(title: "Line Bookmarks", heading: "Bookmarked Lines",
            confirm: "Go to Bookmark", rows: rows, initialSelection: selected)
        chooseNavigationTarget(in: parent, using: sheet, generation: generation) { [weak self] line in
            guard let self, surface.hasBookmark(on: line) else { return }
            surface.goToLine(line, generation: generation)
        }
    }

    var canChooseNavigationTarget: Bool {
        !closing && navigationChoice == nil && window?.isKeyWindow == true && window?.attachedSheet == nil
            && window?.firstResponder === surface.textView
    }

    @objc func findLocalDeclaration(_ sender: Any?) {
        if supportsJSONFormatting { performJSONNavigation(.follow); return }
        if selectedSyntaxLanguage == .html || supportsXMLReferenceNavigation || selectedSyntaxLanguage?.isStylesheet == true
            || selectedSyntaxLanguage == .httpRequest || selectedSyntaxLanguage == .dotenv
            || selectedSyntaxLanguage == .dockerfile || selectedSyntaxLanguage == .makefile || selectedSyntaxLanguage == .ninja
            || selectedSyntaxLanguage == .nginx
            || selectedSyntaxLanguage == .vhdl || hasHCLReferenceAtCaret || hasBazelLabelAtCaret {
            findDraftReference(.target)
            return
        }
        if selectedSyntaxLanguage == .markdown {
            guard canChooseNavigationTarget else { return }
            surface.lineCommands.performCurrent(.followMarkdownHeading, generation: surface.generation)
            return
        }
        if selectedSyntaxLanguage == .yaml {
            guard canChooseNavigationTarget, surface.canFollowYAMLAlias else { return }
            guard let anchor = surface.selectedYAMLAnchor() else {
                reportNavigation("No earlier matching anchor was found in this YAML document.")
                return
            }
            _ = surface.goToTextOffset(anchor.location, generation: surface.generation)
            return
        }
        guard canChooseNavigationTarget, surface.canFindDeclaration, let parent = window else { return }
        let candidates = surface.matchingDeclarations()
        guard let first = candidates.first else { reportNavigation("No recognized declaration for this text in the current file."); return }
        let generation = surface.generation
        let jump: @MainActor (EditorDocumentOutline.Entry) -> Void = { [weak self] entry in
            guard let self, surface.goToTextOffset(entry.offset, generation: generation) else { return }
            reportNavigation("Declaration at line \(entry.line.formatted()).")
        }
        if candidates.count == 1 { jump(first.entry); return }
        let sheet = NativeChoiceSheet<EditorDocumentOutline.Entry>(title: "Choose Declaration",
            heading: "Declarations in This File", confirm: "Go to Declaration", rows: candidates.map {
                .init(title: $0.preview, detail: "Line \($0.entry.line.formatted())", value: $0.entry)
            })
        chooseNavigationTarget(in: parent, using: sheet, generation: generation, accept: jump)
    }

    var canFollowDraftReference: Bool {
        canChooseNavigationTarget && surface.canGoToLine
            && surface.textView.selectedRanges.count == 1 && surface.textView.selectedRange().length == 0
            && !surface.textView.hasMarkedText()
    }

    var supportsCargoFeatures: Bool {
        selectedSyntaxLanguage == .toml && (openSearchName as NSString).lastPathComponent == "Cargo.toml"
    }

    @objc func findCargoFeature(_ sender: Any?) {
        if supportsCargoFeatures { findDraftReference(.target) }
    }

    var hasHCLReferenceAtCaret: Bool {
        guard selectedSyntaxLanguage == .hcl, surface.textView.selectedRanges.count == 1 else { return false }
        let selected = surface.textView.selectedRange()
        return selected.length == 0
            && EditorHCLSyntax.recognizesReference(in: surface.textView.string as NSString, at: selected.location)
    }

    var hasBazelLabelAtCaret: Bool {
        selectedSyntaxLanguage == .starlark && EditorStarlarkOutline.isBazelBuildFile(openSearchName)
            && surface.hasLocalBazelLabelAtCaret
    }

    @objc func findHTMLAnchorLinks(_ sender: Any?) {
        if selectedSyntaxLanguage == .html { findDraftReference(.references) }
    }

    @objc func findXMLElementReferences(_ sender: Any?) {
        if supportsXMLReferenceNavigation { findDraftReference(.references) }
    }

    @objc func findCSSCustomPropertyReferences(_ sender: Any?) {
        if selectedSyntaxLanguage?.isStylesheet == true { findDraftReference(.references) }
    }

    @objc func findHTTPVariableReferences(_ sender: Any?) {
        if selectedSyntaxLanguage == .httpRequest { findDraftReference(.references) }
    }

    @objc func findDotEnvVariableReferences(_ sender: Any?) {
        if selectedSyntaxLanguage == .dotenv { findDraftReference(.references) }
    }

    @objc func findNginxUpstreamReferences(_ sender: Any?) {
        if selectedSyntaxLanguage == .nginx { findDraftReference(.references) }
    }

    @objc func findProtobufType(_ sender: Any?) {
        if selectedSyntaxLanguage == .protobuf { findDraftReference(.target) }
    }

    @objc func findProtobufTypeReferences(_ sender: Any?) {
        if selectedSyntaxLanguage == .protobuf { findDraftReference(.references) }
    }

    @objc func findPrismaType(_ sender: Any?) {
        if selectedSyntaxLanguage == .prisma { findDraftReference(.target) }
    }

    @objc func findPrismaTypeReferences(_ sender: Any?) {
        if selectedSyntaxLanguage == .prisma { findDraftReference(.references) }
    }

    @objc func findSQLCTEDeclaration(_ sender: Any?) {
        if selectedSyntaxLanguage == .sql { findDraftReference(.target) }
    }

    @objc func reviewSQLStatements(_ sender: Any?) {
        guard canFollowDraftReference, selectedSyntaxLanguage == .sql, let parent = window else { return }
        reviewDraftChoice(in: parent, prepare: { EditorSQLStatements.read($0, cancelled: { Task.isCancelled }) },
            makeChoice: { editor, report -> NativeChoiceSheet<NSRange>? in
                guard case .statements(let statements, let more) = report else {
                    editor.reportNavigation("SQL statement boundaries could not be checked in this draft.")
                    return nil
                }
                guard !statements.isEmpty else { editor.reportNavigation("No SQL statements in this draft."); return nil }
                let rows = statements.map { statement in
                    NativeChoiceSheet<NSRange>.Row(title: statement.title,
                        detail: "Line \(statement.line.formatted())", value: statement.range)
                }
                return NativeChoiceSheet(title: "SQL Statements", heading: "Statements in This Draft", confirm: "Select Statement",
                    rows: rows, note: more ? "Showing the first \(rows.count.formatted()) statements." : nil,
                    filterPrompt: "Filter statements")
            }) { editor, range, generation in
                editor.surface.goToTextRange(range, generation: generation)
            }
    }

    @objc func findGraphQLFragment(_ sender: Any?) {
        if selectedSyntaxLanguage == .graphql { findDraftReference(.target) }
    }

    @objc func findGraphQLFragmentSpreads(_ sender: Any?) {
        if selectedSyntaxLanguage == .graphql { findDraftReference(.references) }
    }

    @objc func findCMakeDefinition(_ sender: Any?) {
        if selectedSyntaxLanguage == .cmake { findDraftReference(.target) }
    }

    @objc func findCMakeReferences(_ sender: Any?) {
        if selectedSyntaxLanguage == .cmake { findDraftReference(.references) }
    }

    @objc func findMakefileDependents(_ sender: Any?) {
        if selectedSyntaxLanguage == .makefile { findDraftReference(.references) }
    }

    @objc func findNinjaRuleUses(_ sender: Any?) {
        if selectedSyntaxLanguage == .ninja { findDraftReference(.references) }
    }

    @objc func findDockerStageReferences(_ sender: Any?) {
        if selectedSyntaxLanguage == .dockerfile { findDraftReference(.references) }
    }

    @objc func findTaskfileDefinition(_ sender: Any?) {
        if supportsTaskfileNavigation { findDraftReference(.target) }
    }

    @objc func findTaskfileCalls(_ sender: Any?) {
        if supportsTaskfileNavigation { findDraftReference(.references) }
    }

    @objc func findYAMLDependency(_ sender: Any?) {
        if yamlDependencyNavigation != nil { findDraftReference(.target) }
    }

    @objc func findYAMLDependents(_ sender: Any?) {
        if yamlDependencyNavigation != nil { findDraftReference(.references) }
    }

    func findDraftReference(_ direction: EditorDraftReferenceDirection) {
        guard canFollowDraftReference, let parent = window, let language = selectedSyntaxLanguage else { return }
        let caret = surface.textView.selectedRange().location
        let generation = surface.generation
        let encoding = surface.documentFormat.encoding
        let dependencies = yamlDependencyNavigation
        reviewDraftSource(in: parent, prepare: { draft in
            switch language {
            case .html:
                return EditorHTMLFragments.find(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .xml:
                return try EditorXMLReferences.find(.atCaret(caret, direction), in: draft, encoding: encoding)
            case .httpRequest:
                return EditorHTTPRequestSyntax.findVariable(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .dotenv:
                return EditorDotEnvSyntax.find(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .protobuf:
                return EditorProtobufReferences.find(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .prisma:
                return EditorPrismaSyntax.findType(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .dockerfile:
                return EditorBuildSyntax.dockerStage(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .makefile:
                return EditorMakefileNavigation.find(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .ninja:
                return EditorNinjaSyntax.findRule(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .nginx:
                return EditorNginxSyntax.findUpstream(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .starlark:
                return EditorStarlarkOutline.findLocalTarget(in: draft, at: caret, cancelled: { Task.isCancelled })
            case .sql:
                return EditorSQLCTENavigation.declaration(in: draft, at: caret, cancelled: { Task.isCancelled })
            case .graphql:
                return EditorGraphQLSyntax.findFragment(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .cmake:
                return EditorCMakeSyntax.findReference(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .toml:
                return EditorTOMLOutline.cargoFeature(in: draft, at: caret, cancelled: { Task.isCancelled })
            case .yaml:
                if let dependencies {
                    return dependencies.find(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
                }
                return EditorTaskfileNavigation.find(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .hcl:
                return EditorHCLSyntax.declaration(in: draft, at: caret, cancelled: { Task.isCancelled })
            case .vhdl:
                return EditorVHDLSyntax.declaration(in: draft, at: caret, cancelled: { Task.isCancelled })
            default:
                return EditorCSSCustomProperties.find(in: draft, language: language, at: caret,
                                                  toward: direction, cancelled: { Task.isCancelled })
            }
        }) { editor, result in
            switch result {
            case .unavailable(let message):
                editor.reportNavigation(message)
                return nil
            case .matches(let identifier, let matches, let hasMore):
                if direction == .target, matches.count == 1, let match = matches.first {
                    if editor.surface.goToTextOffset(match.offset, generation: generation) {
                        let target = switch language {
                        case .html: "HTML anchor"
                        case .xml: "XML element ID"
                        case .httpRequest: "HTTP variable declaration"
                        case .dotenv: "Environment variable declaration"
                        case .dockerfile: "Docker stage"
                        case .makefile: "Makefile target"
                        case .ninja: "Ninja rule"
                        case .nginx: "nginx upstream"
                        case .starlark: "Bazel target"
                        case .sql: "SQL CTE declaration"
                        case .graphql: "GraphQL fragment"
                        case .protobuf: "Protobuf type declaration"
                        case .prisma: "Prisma type declaration"
                        case .cmake: "CMake definition"
                        case .toml: "Cargo feature declaration"
                        case .yaml:
                            switch dependencies {
                            case .workflow: "Workflow job"
                            case .compose: "Compose service"
                            case nil: "Task definition"
                            }
                        case .hcl: "HCL value declaration"
                        case .vhdl: "VHDL declaration"
                        default: "CSS custom property"
                        }
                        editor.reportNavigation("\(target) at line \(match.line.formatted()).")
                    }
                    return nil
                }
                let rows = matches.map { NativeChoiceSheet<Int>.Row(title: $0.excerpt,
                    detail: "Line \($0.line.formatted())", value: $0.offset) }
                let title: String, confirm: String
                switch (language, direction) {
                case (.html, .target): (title, confirm) = ("HTML Link Targets", "Go to Anchor")
                case (.html, .references): (title, confirm) = ("HTML Fragment Links", "Go to Link")
                case (.xml, .references): (title, confirm) = ("XML Element References", "Go to Reference")
                case (.httpRequest, .target): (title, confirm) = ("HTTP Variable Declarations", "Go to Declaration")
                case (.httpRequest, .references): (title, confirm) = ("HTTP Variable References", "Go to Reference")
                case (.dotenv, .target): (title, confirm) = ("Environment Variable Declarations", "Go to Declaration")
                case (.dotenv, .references): (title, confirm) = ("Environment Variable References", "Go to Reference")
                case (.protobuf, .target): (title, confirm) = ("Protobuf Types", "Go to Type")
                case (.protobuf, .references): (title, confirm) = ("Protobuf Type References", "Go to Reference")
                case (.prisma, .target): (title, confirm) = ("Prisma Types", "Go to Type")
                case (.prisma, .references): (title, confirm) = ("Prisma Type References", "Go to Field")
                case (.sql, .target): (title, confirm) = ("SQL CTE Declarations", "Go to Declaration")
                case (.graphql, .target): (title, confirm) = ("GraphQL Fragments", "Go to Fragment")
                case (.graphql, .references): (title, confirm) = ("GraphQL Fragment Spreads", "Go to Spread")
                case (.cmake, .target): (title, confirm) = ("CMake Definitions", "Go to Definition")
                case (.cmake, .references): (title, confirm) = ("CMake References", "Go to Reference")
                case (.toml, .target): (title, confirm) = ("Cargo Features", "Go to Feature")
                case (.makefile, .target): (title, confirm) = ("Makefile Targets", "Go to Target")
                case (.makefile, .references): (title, confirm) = ("Makefile Dependents", "Go to Prerequisite")
                case (.ninja, .references): (title, confirm) = ("Ninja Rule Uses", "Go to Build Statement")
                case (.nginx, .references): (title, confirm) = ("nginx Upstream References", "Go to Reference")
                case (.dockerfile, .references): (title, confirm) = ("Docker Stage References", "Go to Reference")
                case (.yaml, .target):
                    title = switch dependencies {
                    case .workflow: "Workflow Jobs"
                    case .compose: "Compose Services"
                    case nil: "Task Definitions"
                    }
                    confirm = "Go to Definition"
                case (.yaml, .references):
                    switch dependencies {
                    case .workflow: (title, confirm) = ("Dependent Jobs", "Go to Dependency")
                    case .compose: (title, confirm) = ("Dependent Services", "Go to Dependency")
                    case nil: (title, confirm) = ("Task Calls", "Go to Call")
                    }
                case (.vhdl, .target): (title, confirm) = ("VHDL Declarations", "Go to Declaration")
                case (_, .target): (title, confirm) = ("CSS Custom Property Declarations", "Go to Declaration")
                case (_, .references): (title, confirm) = ("CSS Custom Property References", "Go to Reference")
                }
                let note: String? = if hasMore { "Showing the first \(rows.count.formatted()) matches." }
                    else if language == .protobuf { "References in this draft. When imports are present, only absolute type names are checked." }
                    else if language == .dockerfile { "Literal FROM, COPY --from, and RUN bind mount references in this draft." }
                    else { nil }
                return NativeChoiceSheet(title: title, heading: language == .html ? "#" + identifier : identifier, confirm: confirm,
                    rows: rows, note: note,
                    filterPrompt: rows.count > 8 ? "Filter matches" : nil)
            }
        }
    }

    @objc func findYAMLAliases(_ sender: Any?) {
        guard canChooseNavigationTarget, let parent = window, let query = surface.yamlAliasQuery() else { return }
        reviewDraftSource(in: parent, prepare: { _ in query.results(cancelled: { Task.isCancelled }) }) { editor, result in
            guard let result else { editor.reportNavigation("No matching anchor was found in this YAML document."); return nil }
            guard !result.matches.isEmpty else { editor.reportNavigation("This YAML anchor has no aliases."); return nil }
            return NativeChoiceSheet<Int>(title: "YAML Aliases",
                heading: result.overflow ? "First 128 Aliases in This YAML Document" : "Aliases in This YAML Document",
                confirm: "Go to Alias", rows: result.matches.map {
                    .init(title: $0.label, detail: "Line \($0.line.formatted())", value: $0.offset)
                }, filterPrompt: result.matches.count > 8 ? "Filter aliases" : nil)
        }
    }

    enum CallParameterChoice: Sendable {
        case declaration(Int, String), copy(String)
    }

    @objc func showCallParameters(_ sender: Any?) {
        guard canChooseNavigationTarget, let parent = window, let query = surface.callParameterQuery() else { return }
        let language = query.language.title
        let clipboard = navigationPasteboard, revision = clipboard.changeCount
        reviewDraftChoice(in: parent, prepare: { _ in query.matches(cancelled: { Task.isCancelled }) },
            makeChoice: { editor, result -> NativeChoiceSheet<CallParameterChoice>? in
                guard let result, !result.candidates.isEmpty else {
                    editor.reportNavigation("No matching \(language) declaration was found for this call in the current draft.")
                    return nil
                }
                let heading = result.argument.map { "\(result.name) · Argument \($0.formatted())" } ?? result.name
                let rows = result.candidates.map { candidate -> NativeChoiceSheet<CallParameterChoice>.Row in
                    let line = "Line \(candidate.entry.line.formatted())"
                    let detail = candidate.parameter.map { "Possible parameter \($0) · \(line)" } ?? line
                    return .init(title: candidate.signature, detail: detail,
                        value: .declaration(candidate.entry.offset, candidate.signature))
                }
                return NativeChoiceSheet(title: "\(language) Call Parameters", heading: heading,
                    rows: rows, primary: .init(title: "Go to Declaration") { value, _ in value },
                    alternate: .init(title: "Copy Signature", identifier: "editor-copy-call-signature") { value, _ in
                        if case .declaration(_, let signature) = value { return .copy(signature) }
                        return value
                    }, note: result.hasMore ? "Showing eight local declarations." : nil,
                    size: .init(width: 520, height: result.hasMore ? 285 : 245), fitsShortList: rows.count <= 2)
            }, accept: { editor, choice, generation in
                switch choice {
                case .declaration(let offset, _):
                    editor.surface.goToTextOffset(offset, generation: generation)
                case .copy(let signature):
                    editor.copyNavigationReference(signature, to: clipboard, expectedRevision: revision,
                        kind: "signature", success: "Copied the signature.")
                }
            })
    }

    func canFillCallArguments(for language: TextSyntaxLanguage) -> Bool {
        selectedSyntaxLanguage == language && !readOnlyPresentation && !documentWorking
            && canChooseNavigationTarget && surface.canFillArguments
    }

    struct CallArgumentChoice: Sendable {
        let template: EditorArgumentTemplate
        let range: NSRange
    }

    @discardableResult
    func updateCallArgumentMenu(_ item: NSMenuItem?) -> TextSyntaxLanguage? {
        guard let language = selectedSyntaxLanguage, EditorCallParameterQuery.supportsArgumentTemplates(language) else {
            item?.isHidden = true
            return nil
        }
        item?.isHidden = false
        item?.title = "Fill \(language.title) Call Arguments…"
        return language
    }

    @objc func fillLanguageCallArguments(_ sender: Any?) {
        guard let language = updateCallArgumentMenu(sender as? NSMenuItem) else { return }
        fillCallArguments(for: language)
    }

    func fillCallArguments(for language: TextSyntaxLanguage) {
        guard canFillCallArguments(for: language), let parent = window, let query = surface.callParameterQuery() else { return }
        reviewDraftChoice(in: parent, prepare: { _ in
            query.matches(includeArgumentTemplates: true, cancelled: { Task.isCancelled })
        }, makeChoice: { editor, result -> NativeChoiceSheet<CallArgumentChoice>? in
            guard let result, let range = result.emptyArguments, !result.candidates.isEmpty else {
                editor.reportNavigation(language == .powershell
                    ? "Place the caret after a bare local PowerShell function name with recognized mandatory parameters."
                    : "Place the caret inside an empty \(language.title) call with recognized arguments in this draft.")
                return nil
            }
            let rows = result.candidates.compactMap { candidate -> NativeChoiceSheet<CallArgumentChoice>.Row? in
                guard let template = candidate.argumentTemplate else { return nil }
                return .init(title: candidate.signature, detail: "Line \(candidate.entry.line.formatted())",
                             value: .init(template: template, range: range))
            }
            return .init(title: "Fill \(language.title) Call Arguments", heading: result.name, confirm: "Insert Arguments",
                         rows: rows, note: result.hasMore ? "Showing eight local declarations." : nil)
        }, accept: { editor, choice, generation in
            guard !editor.documentWorking, let window = editor.window else { return }
            if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
            guard window.makeFirstResponder(editor.surface.textView),
                  editor.surface.applyArguments(choice.template, to: choice.range, generation: generation) else { return }
            editor.reportNavigation("Tab moves to the next argument. Shift-Tab moves back.")
        })
    }

    @objc func findNameInCode(_ sender: Any?) {
        guard canChooseNavigationTarget, let parent = window, parent.firstResponder === surface.textView,
              let query = surface.codeNameSearch() else { return }
        reviewDraftSource(in: parent, prepare: { query.find(in: $0, cancelled: { Task.isCancelled }) }) { editor, result in
            guard let result, result.matches.count > 1 else {
                editor.reportNavigation("No other matching name was found in this code.")
                return nil
            }
            let rows = result.matches.map { match -> NativeChoiceSheet<Int>.Row in
                let location = "Line \(match.line.formatted()) · Column \(match.column.formatted())"
                let detail = match.offset == query.origin.location ? location + " · Current name" : location
                return .init(title: match.excerpt, detail: detail, value: match.offset)
            }
            let next = result.matches.firstIndex { $0.offset > query.origin.location } ?? 0
            let note = result.isPartial ? "Showing the first \(EditorCodeNameSearch.maximumMatches) matches." : nil
            return NativeChoiceSheet(title: "Find Name in Code", heading: "\(result.name) in This Draft",
                confirm: "Go to Match", rows: rows, initialSelection: next, note: note,
                filterPrompt: result.matches.count > 8 ? "Filter matches" : nil)
        }
    }

    var canRenameYAMLAnchor: Bool {
        selectedSyntaxLanguage == .yaml && !readOnlyPresentation && !documentWorking && canChooseNavigationTarget
            && surface.lineCommands.canPerform && surface.canFindYAMLAliases
    }

    @objc func renameYAMLAnchor(_ sender: Any?) {
        guard canRenameYAMLAnchor, let parent = window, let query = surface.yamlAliasQuery() else { return }
        let generation = surface.generation, origin = surface.textView.selectedRange(), format = surface.documentFormat
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let self, let parent else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !closing && !readOnlyPresentation && !documentWorking && window === parent
                    && parent.isVisible && parent.attachedSheet == nil && selectedSyntaxLanguage == .yaml
                    && surface.generation == generation && surface.textView.isEditable
                    && !surface.textView.hasMarkedText() && surface.textView.selectedRanges.count == 1
                    && surface.textView.selectedRange() == origin
            }
            let plan = await EditorBackgroundWork.run { query.rename(cancelled: { Task.isCancelled }) }
            guard isCurrent(), parent.isKeyWindow, parent.firstResponder === surface.textView else { return }
            guard let plan else {
                reportNavigation("Traverse couldn’t check every reference needed to rename this anchor.")
                return
            }
            let action = "Rename YAML Anchor"
            let message = switch plan.aliasCount {
            case 0: "Change this anchor’s name. It has no aliases."
            case 1: "Change this anchor’s name and update its alias."
            default: "Change this anchor’s name and update its \(plan.aliasCount.formatted()) aliases."
            }
            let sheet = NativeTextInputSheet(title: action, confirmTitle: "Rename", message: message,
                initial: plan.name, fieldLabel: "Anchor name", validate: plan.validationMessage)
            guard let name = await sheet.choose(in: parent), isCurrent() else { return }
            let makeEdit = Task.detached(priority: .userInitiated) { () throws -> (EditorIndentationReplacement, TextDocumentValue)? in
                try Task.checkCancellation()
                guard let edit = plan.replacement(for: name), let range = Range(edit.range, in: query.text) else { return nil }
                let value = try TextDocumentValue.edited(query.text.replacingCharacters(in: range, with: edit.text), format: format)
                return (edit, value)
            }
            let prepared = try? await withTaskCancellationHandler { try await makeEdit.value } onCancel: { makeEdit.cancel() }
            guard isCurrent(), parent.isKeyWindow || NSApp.keyWindow == nil else { return }
            guard let (edit, value) = prepared, surface.textView.string.utf16.elementsEqual(query.text.utf16) else {
                reportNavigation("The new name couldn’t be used in the current draft.")
                return
            }
            if surface.applyTextReplacement(edit, expecting: value, action: action) {
                parent.makeFirstResponder(surface.textView)
                reportNavigation("Renamed the YAML anchor.")
            }
        }
    }

    @objc func reviewYAMLAnchors(_ sender: Any?) {
        guard selectedSyntaxLanguage == .yaml, canChooseNavigationTarget, !surface.textView.hasMarkedText(), let parent = window else { return }
        let limit = 128
        reviewDraftSource(in: parent, prepare: { draft -> (EditorYAMLSyntax.ReferenceReport, EditorLineIndex, String)? in
            guard draft.utf8.count <= EditorDocumentPreview.maximumBytes,
                  case .tokens(let tokens) = TextSyntax.color(draft, language: .yaml, cancelled: { Task.isCancelled }),
                  let report = EditorYAMLSyntax.references(in: draft as NSString, tokens: tokens, maximumAnchors: limit,
                    cancelled: { Task.isCancelled }) else { return nil }
            return (report, EditorLineIndex(draft), draft)
        }) { editor, prepared in
            guard let (references, lines, draft) = prepared else {
                editor.reportNavigation("Traverse could only check part of the YAML references."); return nil
            }
            guard !references.anchors.isEmpty else {
                editor.reportNavigation(references.coverageIsPartial
                    ? "No inline YAML anchors could be checked in this draft." : "No YAML anchors in this draft.")
                return nil
            }
            let source = draft as NSString
            let choices = references.anchors.compactMap { anchor -> NativeChoiceSheet<Int>.Row? in
                guard let excerpt = EditorFindPlan.excerpt(for: anchor.range, in: source, lines: lines) else { return nil }
                let uses = anchor.aliases == 0 ? "No aliases" : anchor.aliases == 1 ? "1 alias" : "\(anchor.aliases.formatted()) aliases"
                return .init(title: excerpt.text, detail: "Line \(excerpt.line.formatted()) · \(uses)", value: anchor.range.location)
            }
            let note = references.coverageIsPartial ? "Some YAML references use syntax Traverse couldn’t check."
                : references.hasMoreAnchors ? "Showing the first \(limit) anchors." : nil
            return NativeChoiceSheet(title: "YAML Anchors", heading: "Anchor Definitions in This Draft", confirm: "Go to Anchor",
                rows: choices, note: note, filterPrompt: choices.count > 8 ? "Filter anchors" : nil)
        }
    }

    @objc func completeLocalName(_ sender: Any?) {
        if supportsJSONFormatting { completeWithJSONSchema(sender); return }
        guard canChooseNavigationTarget, surface.canCompleteLocalName, let parent = window else { return }
        guard let request = surface.nameCompletion(), let first = request.entries.first else {
            reportNavigation("No name in this file completes the text at the caret.")
            return
        }
        let insert: @MainActor (EditorDocumentOutline.Entry) -> Void = { [weak self] entry in
            guard let self else { return }
            if surface.completeLocalName(entry, with: request) { reportNavigation("Completed name.") }
        }
        if request.entries.count == 1 { insert(first); return }
        let sheet = NativeChoiceSheet<EditorDocumentOutline.Entry>(title: "Complete Name",
            heading: "Matching Names in This File", confirm: "Complete Name", rows: request.entries.map {
                .init(title: $0.title, detail: "Declared at line \($0.line.formatted())", value: $0)
            }, filterPrompt: request.entries.count > 8 ? "Filter names" : nil)
        chooseNavigationTarget(in: parent, using: sheet, generation: request.input.generation, accept: insert)
    }

    struct ProjectNameMatch: Sendable {
        let entry: EditorDocumentOutline.Entry
        let source: EditorBufferIdentity
        let fileName: String
    }

    var supportsProjectNameCompletion: Bool {
        selectedSyntaxLanguage.map(EditorDocumentOutline.declarationLanguages.contains) == true
    }

    func projectCompletionOutline(in folder: URL, language: TextSyntaxLanguage) -> NativeTextEditorSurface.OutlinePresentation? {
        guard fileSidebar?.files?.projectFolder == folder, let outline = surface.currentOutlineForSymbols,
              outline.language == language else { return nil }
        return outline
    }

    @objc func completeProjectName(_ sender: Any?) {
        guard canChooseNavigationTarget, let input = surface.nameCompletionInput(),
              input.scopedMembers == nil,
              EditorDocumentOutline.declarationLanguages.contains(input.language),
              let folder = fileSidebar?.files?.projectFolder, let parent = window else { return }
        let peers = Self.openSearchDocuments().lazy.filter { $0 !== self }.compactMap { peer in
            peer.projectCompletionOutline(in: folder, language: input.language).map { (peer, $0) }
        }.prefix(EditorOpenSearch.maximumBuffers)
        var seen = Set<[UInt16]>()
        var rows: [NativeChoiceSheet<ProjectNameMatch>.Row] = []
        editors: for (peer, outline) in peers {
            for entry in outline.value.completions(for: input.prefix, language: input.language, near: 0, allowsAbbreviations: false) {
                guard seen.insert(Array(entry.title.utf16)).inserted else { continue }
                let match = ProjectNameMatch(entry: entry, source: peer.openBufferIdentity, fileName: peer.openSearchName)
                rows.append(.init(title: entry.title, detail: "\(match.fileName) · Line \(entry.line.formatted())", value: match))
                if rows.count == 100 { break editors }
            }
        }
        guard !rows.isEmpty else { reportNavigation("No matching name in the most recent open project files."); return }
        let sheet = NativeChoiceSheet<ProjectNameMatch>(title: "Complete Project Name",
            heading: "Matching Names in Open Project Files", confirm: "Complete Name", rows: rows,
            filterPrompt: rows.count > 8 ? "Filter by name or file" : nil)
        chooseNavigationTarget(in: parent, using: sheet, generation: input.generation) { [weak self] match in
            guard let self, fileSidebar?.files?.projectFolder == folder,
                  let peer = Self.openSearchDocuments().first(where: { $0.openBufferIdentity == match.source }),
                  peer.projectCompletionOutline(in: folder, language: input.language)?.value.entries.contains(match.entry) == true else {
                self?.reportNavigation("The declaration or project changed. Try again.")
                return
            }
            if surface.applyNameCompletion(match.entry.title, using: input) { reportNavigation("Completed name from \(match.fileName).") }
            else { reportNavigation("The text or selection changed. Try again.") }
        }
    }

    @objc func insertCodeSnippet(_ sender: Any?) {
        guard canChooseNavigationTarget, let parent = window, let language = selectedSyntaxLanguage,
              surface.snippetInsertionIsAvailable else { return }
        let choices = EditorCodeSnippet.available(for: language)
        guard !choices.isEmpty else { return }
        let sheet = NativeChoiceSheet<EditorCodeSnippet>(title: "Insert Code Snippet",
            heading: "\(language.title) Snippets", confirm: "Insert", rows: choices.map {
                .init(title: $0.title, detail: $0.header, value: $0)
            })
        chooseNavigationTarget(in: parent, using: sheet, generation: surface.generation) { [weak self, weak parent] snippet in
            guard let self, let parent else { return }
            if !parent.isKeyWindow { parent.makeKeyAndOrderFront(nil) }
            guard parent.makeFirstResponder(surface.textView), surface.snippetInsertionIsAvailable else { return }
            surface.lineCommands.perform(.insertSnippet(snippet, surface.textView.indentationPreferences))
        }
    }

    @objc func insertPythonDocstring(_ sender: Any?) {
        guard let scope = surface.pythonDocstringScope() else { return }
        surface.lineCommands.performCurrent(.insertPythonDocstring(scope), generation: surface.generation)
    }

    func chooseNavigationTarget<Value: Sendable>(in parent: NSWindow, using sheet: NativeChoiceSheet<Value>,
                                                generation: UUID, accept: @escaping @MainActor (Value) -> Void) {
        let language = selectedSyntaxLanguage, selection = surface.textView.selectedRange()
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let parent, let choice = await sheet.choose(in: parent), let self,
                  !Task.isCancelled, !closing, window === parent, parent.isVisible,
                  parent.attachedSheet == nil, parent.isKeyWindow || NSApp.keyWindow == nil || sheet.isReturningKeyFocus else { return }
            guard surface.generation == generation, selectedSyntaxLanguage == language, surface.textView.selectedRanges.count == 1,
                  surface.textView.selectedRange() == selection, !surface.textView.hasMarkedText() else {
                reportNavigation("The text or selection changed. Try again.")
                return
            }
            accept(choice)
        }
    }
    @objc func visitTextLocation(_ sender: NSMenuItem) {
        guard !closing, let direction = EditorJumpDirection(rawValue: sender.tag) else { return }
        EditorDocumentNavigation.shared.visit(direction, from: self)
    }
    @objc func visitUnsavedChange(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let direction = EditorJumpDirection(rawValue: sender.tag),
              let line = surface.unsavedChangeLine(toward: direction) else { return }
        surface.goToLine(line, generation: surface.generation)
    }
    @objc func reviewSelectedUnsavedLine(_ sender: Any?) {
        if let line = surface.selectedUnsavedLine { _ = reviewUnsavedLine(line) }
    }

    @objc func chooseUnsavedChange(_ sender: Any?) {
        guard canChooseNavigationTarget, surface.canGoToLine, let parent = window,
              let changes = surface.unsavedLineChanges, !changes.marks.isEmpty else { return }
        let generation = surface.generation
        let line = surface.selectedUnsavedLine.map { $0 - 1 }
        let selected = changes.marks.firstIndex { mark in line.map(mark.lines.contains) == true } ?? 0
        let rows = changes.marks.map { mark -> NativeChoiceSheet<EditorUnsavedLineChanges.Mark>.Row in
            let title: String
            switch mark.kind {
            case .added: title = "Added " + mark.change.currentLineLabel
            case .changed: title = "Edited " + mark.change.currentLineLabel
            case .removed: title = "Deleted " + mark.change.beforeLineLabel
            }
            return .init(title: title, detail: "Saved \(mark.change.beforeLineLabel) · Edited \(mark.change.currentLineLabel)", value: mark)
        }
        let preview: NativeChoiceSheet<EditorUnsavedLineChanges.Mark>.SelectionPreview?
        if let capture = captureComparison?(), let identity = capture.right.editor, identity == editableBufferIdentity {
            let beforeLength = capture.left.text.utf16.count, currentLength = capture.right.text.utf16.count
            preview = changes.marks.allSatisfy {
                NSMaxRange($0.change.beforeRange) <= beforeLength && NSMaxRange($0.change.currentRange) <= currentLength
            } ? EditorChangeExcerpt.selectionPreview(before: ("Saved", capture.left.text),
                after: ("Edited", capture.right.text), change: \.change) : nil
        } else { preview = nil }
        let sheet = NativeChoiceSheet(title: "Go to Unsaved Change", heading: "Changes Since Save", confirm: "Go to Change",
            rows: rows, initialSelection: selected, preview: preview,
            size: preview.map { _ in EditorChangeExcerpt.choiceSize(in: parent) })
        chooseNavigationTarget(in: parent, using: sheet, generation: generation) { [weak self] mark in
            guard let self else { return }
            let line = mark.lines.lowerBound
            guard let current = surface.unsavedLineChanges, current.baselineID == changes.baselineID, current.mark(at: line) == mark else {
                reportNavigation("The saved version changed. Open the list again.")
                return
            }
            surface.goToLine(line + 1, generation: generation)
        }
    }

    func reviewUnsavedLine(_ line: Int) -> Bool {
        guard canCompare, let parent = window, parent.isKeyWindow,
              let marks = surface.unsavedLineChanges, let mark = marks.mark(at: line - 1),
              let capture = captureComparison?(), let identity = capture.right.editor, identity == editableBufferIdentity,
              NSMaxRange(mark.change.beforeRange) <= capture.left.text.utf16.count,
              NSMaxRange(mark.change.currentRange) <= capture.right.text.utf16.count else { return false }
        closeContextPopover()
        let content = EditorUnsavedChangePreview(mark.change, capture: capture) { [weak self, weak parent] in
            guard let self, let parent, window === parent, canCompare, contextPopover?.isShown == true,
                  contextPopover?.contentViewController is EditorUnsavedChangePreview,
                  editableBufferIdentity == identity, surface.unsavedLineChanges?.baselineID == marks.baselineID,
                  surface.unsavedLineChanges?.mark(at: line - 1) == mark else {
                self?.closeContextPopover(); return
            }
            closeContextPopover()
            if savedComparison()?.present(capture, at: mark.change) != true {
                reportNavigation("Finish the current comparison, then open this change again.")
            }
        }
        let (anchor, rect) = surface.unsavedLineAnchor(line)
        return showContextPopover(content, relativeTo: rect, in: anchor, edge: .maxX, behavior: .semitransient)
    }

    func showContextPopover(_ content: NSViewController, relativeTo rect: NSRect, in anchor: NSView,
                                    edge: NSRectEdge, behavior: NSPopover.Behavior = .transient) -> Bool {
        let popover = NSPopover()
        popover.behavior = behavior
        let motion = commandDiscoverySettings?.motion ?? .init()
        popover.animates = motion.mode == .full && motion.allows(.pages) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.appearance = anchor.effectiveAppearance
        popover.contentViewController = content
        popover.delegate = self
        contextPopover = popover
        popover.show(relativeTo: rect, of: anchor, preferredEdge: edge)
        if !popover.isShown { closeContextPopover(); return false }
        return true
    }

    func closeContextPopover() {
        let previous = contextPopover
        contextPopover = nil
        previous?.close()
    }

    func popoverDidClose(_ notification: Notification) {
        if notification.object as? NSPopover === contextPopover { contextPopover = nil }
    }
    func conflictDestination(toward direction: EditorJumpDirection) -> Int? {
        guard !closing, surface.lineCommands.canNavigate, surface.canGoToLine else { return nil }
        return surface.conflictMarkers?.destination(from: surface.textView.selectedRange().location, toward: direction)
    }
    @objc func visitConflictMarker(_ sender: NSMenuItem) {
        guard let direction = EditorJumpDirection(rawValue: sender.tag), let offset = conflictDestination(toward: direction) else { return }
        surface.goToTextOffset(offset, generation: surface.generation)
    }
    @objc func resolveConflictMarker(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let choice = EditorConflictMarkers.Resolution(rawValue: sender.tag) else { return }
        surface.lineCommands.perform(.resolveConflict(choice))
    }
    func navigateBrackets(_ operation: EditorBracketNavigation) {
        guard !closing, let language = selectedSyntaxLanguage, EditorBracketNavigation.supports(language) else { return }
        surface.lineCommands.perform(.navigateBrackets(operation, language))
    }
    func cancelLineNavigation() { lineNavigation.cancel() }
    @objc func toggleWrap(_ sender: Any?) { surface.setWrapping(wrapping.state == .on); onWrapping?() }
    var documentPreviewFormat: EditorDocumentPreview.Format? {
        if selectedSyntaxLanguage == .xml, EditorXMLCheck.isPropertyListName(openSearchName) { return .propertyList }
        if selectedSyntaxLanguage == .json, (openSearchName as NSString).pathExtension.lowercased() == "ipynb" { return .notebook }
        return .init(selectedSyntaxLanguage)
    }

    var supportsStringCatalogReview: Bool {
        selectedSyntaxLanguage == .json && (openSearchName as NSString).pathExtension.lowercased() == "xcstrings"
    }

    var supportsTaskfileNavigation: Bool {
        selectedSyntaxLanguage == .yaml && !isWorkflowFile && EditorTaskfileNavigation.supports(filename: openSearchName)
    }

    var yamlDependencyNavigation: EditorYAMLDependencyNavigation? {
        guard selectedSyntaxLanguage == .yaml else { return nil }
        if isWorkflowFile { return .workflow }
        return EditorYAMLDependencyNavigation.supportsCompose(filename: openSearchName) ? .compose : nil
    }

    func updateYAMLDependencyCommands(in menu: NSMenu?) {
        let dependencies = yamlDependencyNavigation
        let commands: [(Selector, String)] = [
            (#selector(findYAMLDependency(_:)), dependencies == .compose ? "Go to Compose Service" : "Go to Workflow Job"),
            (#selector(findYAMLDependents(_:)), dependencies == .compose ? "Find Dependent Services…" : "Find Dependent Jobs…"),
        ]
        for (action, title) in commands {
            guard let item = menu?.items.first(where: { $0.action == action }) else { continue }
            item.title = title
            item.isHidden = dependencies == nil
        }
    }

    func updateTaskfileCommands(in menu: NSMenu?) {
        for title in ["Go to Task Definition", "Find Task Calls…", "Review Taskfile Tasks…"] {
            menu?.item(withTitle: title)?.isHidden = !supportsTaskfileNavigation
        }
    }

    @objc func reviewTaskfileTasks(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window else { return }
        reviewDraftSource(in: parent, prepare: { EditorTaskfileNavigation.read($0, cancelled: { Task.isCancelled }) }) {
            editor, report in
            guard let report else {
                editor.reportNavigation("Open a complete Task v3 draft with a literal tasks block.")
                return nil
            }
            guard !report.definitions.isEmpty else {
                editor.reportNavigation("No literal task definitions in this draft.")
                return nil
            }
            return Self.makeTaskfileChoice(report)
        }
    }

    static func makeTaskfileChoice(_ report: EditorTaskfileNavigation.Report) -> NativeChoiceSheet<Int> {
        let rows = report.definitions.map { definition in
            let count = report.callCount(for: definition.name.text)
            let uses = count == 1 ? "1 call" : "\(count.formatted()) calls"
            let details = ["Line \(definition.name.line.formatted())", uses, definition.summary].compactMap { $0 }
            return NativeChoiceSheet<Int>.Row(title: definition.name.text, detail: details.joined(separator: " · "),
                value: definition.name.range.location)
        }
        return NativeChoiceSheet(title: "Taskfile Tasks", heading: "Task Definitions in This Draft", confirm: "Go to Definition",
            rows: rows, filterPrompt: "Filter tasks")
    }

    @objc func reviewSystemdRelationships(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window else { return }
        reviewDraftSource(in: parent, prepare: EditorSystemdUnitRelationships.read) { editor, report in
            guard let report else {
                editor.reportNavigation("Review systemd relationships in drafts up to 128 KiB and 8,192 lines.")
                return nil
            }
            guard !report.entries.isEmpty else {
                editor.reportNavigation(report.hasOmissions
                    ? "The draft uses relationship values that Traverse couldn’t list literally."
                    : "No relationship assignments in this draft.")
                return nil
            }
            return Self.makeSystemdRelationshipsChoice(report)
        }
    }

    static func makeSystemdRelationshipsChoice(_ report: EditorSystemdUnitRelationships.Report) -> NativeChoiceSheet<Int> {
        let rows = report.entries.map { entry in
            NativeChoiceSheet<Int>.Row(title: entry.unit ?? "Empty assignment",
                detail: "\(entry.directive.rawValue)= · Line \(entry.line.formatted())", value: entry.offset,
                section: entry.directive.group.rawValue)
        }
        let note = "Assignments in this draft. Drop-ins and runtime relationships are resolved by systemd."
            + (report.hasOmissions ? " Some values could not be shown." : "")
        return NativeChoiceSheet(title: "systemd Relationships", heading: "Unit Relationships in This Draft", rows: rows,
            primary: .init(title: "Go to Source") { value, _ in value }, note: note, filterPrompt: "Filter units or directives",
            sectionFilter: .init(allTitle: "All Relationships", accessibilityLabel: "Relationship Type"),
            size: .init(width: 570, height: 365))
    }

    func reviewDraftSource<Result: Sendable>(in parent: NSWindow,
            prepare: @escaping @Sendable (String) throws -> Result,
            makeChoice: @escaping (NativeTextEditorWindow, Result) -> NativeChoiceSheet<Int>?) {
        reviewDraftChoice(in: parent, prepare: prepare, makeChoice: makeChoice) { editor, offset, generation in
            editor.surface.goToTextOffset(offset, generation: generation)
        }
    }

    func reviewDraftChoice<Result: Sendable, Value: Sendable>(in parent: NSWindow,
            prepare: @escaping @Sendable (String) throws -> Result,
            makeChoice: @escaping (NativeTextEditorWindow, Result) -> NativeChoiceSheet<Value>?,
            accept: @escaping (NativeTextEditorWindow, Value, UUID) -> Void) {
        let draft = surface.textView.string
        let generation = surface.generation
        let origin = surface.textView.selectedRange()
        let language = selectedSyntaxLanguage
        let name = openSearchName
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let worker = Task.detached(priority: .userInitiated) { try prepare(draft) }
            let prepared = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
            guard let self, let parent, case .success(let result) = prepared else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && !closing && window === parent && parent.isVisible && parent.attachedSheet == nil
                    && selectedSyntaxLanguage == language && openSearchName == name && surface.generation == generation
                    && surface.textView.selectedRanges.count == 1 && surface.textView.selectedRange() == origin
                    && !surface.textView.hasMarkedText()
            }
            guard isCurrent(), parent.isKeyWindow, parent.firstResponder === surface.textView,
                  let sheet = makeChoice(self, result), let choice = await sheet.choose(in: parent), isCurrent(),
                  parent.isKeyWindow || NSApp.keyWindow == nil || sheet.isReturningKeyFocus else { return }
            accept(self, choice, generation)
        }
    }

    @objc func reviewMarkdownLinks(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window else { return }
        reviewDraftSource(in: parent, prepare: EditorMarkdownPreview.reviewLinks) { editor, result in
            switch result {
            case .unavailable(let message): editor.reportNavigation(message)
            case .links(let links, let limited):
                guard !links.isEmpty else { editor.reportNavigation("No Markdown links or images in this draft."); return nil }
                return Self.makeMarkdownLinksChoice(links, limited: limited)
            }
            return nil
        }
    }

    static func makeMarkdownLinksChoice(_ links: [EditorMarkdownPreview.Link], limited: Bool) -> NativeChoiceSheet<Int> {
        let rows = links.map { link in
            let kind = link.isImage ? "Image" : "Link"
            return NativeChoiceSheet<Int>.Row(title: link.label.isEmpty ? kind : link.label,
                detail: "\(kind) · Line \(link.line.formatted()) · \(link.target)", value: link.offset, help: link.target)
        }
        let note = limited ? "Showing the first \(links.count.formatted()) source locations." : nil
        return NativeChoiceSheet(title: "Markdown Links", heading: "Links and Images in This Draft", confirm: "Go to Source",
                                 rows: rows, size: .init(width: 560, height: 345), note: note, filterPrompt: "Filter links and images")
    }

    @objc func reviewStringCatalog(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window else { return }
        reviewDraftSource(in: parent, prepare: { try LocalStringCatalogReview.read($0) }) { editor, result in
            switch result {
            case .invalid(let issue): editor.reportNavigation("Check the JSON on line \(issue.line.formatted()) before reviewing the catalog.")
            case .unsupported: editor.reportNavigation("Review supports the String Catalog 1.0 and 1.1 structures.")
            case .limit: editor.reportNavigation("String Catalog review supports drafts up to 128 KiB with bounded JSON structure.")
            case .rows(let source, let rows, let limited):
                guard !rows.isEmpty else { editor.reportNavigation("This catalog has no string entries."); return nil }
                return Self.makeCatalogChoice(source: source, rows: rows, limited: limited)
            }
            return nil
        }
    }

    static func makeCatalogChoice(source: String, rows: [LocalStringCatalogReview.Row], limited: Bool) -> NativeChoiceSheet<Int> {
        let detail = "Source language \(source)" + (limited ? " · First \(rows.count.formatted()) rows" : "")
        return NativeChoiceSheet(title: "String Catalog", heading: "Translations in This Catalog", confirm: "Go to Source",
            rows: rows.map {
                .init(title: $0.key.isEmpty ? "Empty key" : $0.key, detail: catalogRowDetails($0), value: $0.sourceOffset)
            }, size: .init(width: 560, height: 380), note: detail, filterPrompt: "Filter by key, language, state or text")
    }

    static func catalogRowDetails(_ row: LocalStringCatalogReview.Row) -> String {
        let variants = row.variants.map { variant in
            switch variant {
            case .plural(let form): "Plural \(form)"
            case .device(let device): "Device \(device)"
            case .substitution(let name): "Substitution \(name)"
            }
        }
        let details: [String]
        switch row.content {
        case .unit(let state, let value):
            let label = switch state {
            case "translated": "Translated"
            case "new": "New"
            case "needs_review": "Needs review"
            case "stale": "Stale"
            case "machine_translated": "Machine translated"
            default: state ?? "State not stored"
            }
            details = [label, value.map { $0.isEmpty ? "Empty translation" : $0 } ?? "Value not stored"]
        case .variants: details = ["Variants or substitutions"]
        case .excluded: details = ["Excluded from translation"]
        case .noStoredLocalizations: details = ["No stored localizations"]
        case .unrecognized: details = ["Unrecognized catalog entry"]
        }
        let formats: [String]
        switch row.formatIssue {
        case .arguments(let missing, let added, let changed):
            func numbers(_ values: [Int]) -> String {
                let listed = values.prefix(4).map { $0.formatted() }.joined(separator: ", ")
                return values.count > 4 ? listed + " and \((values.count - 4).formatted()) more" : listed
            }
            formats = [
                missing.isEmpty ? nil : "Missing format arguments \(numbers(missing))",
                added.isEmpty ? nil : "Added format arguments \(numbers(added))",
                changed.isEmpty ? nil : "Format argument types differ at \(numbers(changed))"
            ].compactMap { $0 }
        case .unavailable: formats = ["Format arguments could not be compared"]
        case nil: formats = []
        }
        return ([row.locale].compactMap { $0 } + variants + formats + details).joined(separator: " · ")
    }

    @objc func toggleDocumentPreview(_ sender: Any?) {
        guard !closing, documentPreviewFormat != nil, window?.isKeyWindow == true,
              window?.attachedSheet == nil, !surface.textView.hasMarkedText() else { return }
        if documentViewport?.preview != nil { hideDocumentPreview(refresh: true, animated: true); return }
        showDocumentPreview(animated: true)
    }

    func showInitialReadOnlyPreview() {
        guard readOnlyPresentation else { return }
        showDocumentPreview(animated: false)
    }

    func showDocumentPreview(animated: Bool) {
        guard !closing, let format = documentPreviewFormat, let viewport = documentViewport, viewport.preview == nil else { return }
        let pane = EditorDocumentPreviewPane(format: format, palette: surface.syntaxPalette, findColor: surface.textView.findHighlightColor,
                                             fontFamily: surface.fontFamily)
        pane.onSource = { [weak self] position, generation in
            guard let self, canNavigateEditorAreas, documentPreviewFormat == format else { return }
            let moved = if let offset = position.offset { surface.goToTextOffset(offset, generation: generation) }
            else { surface.goToLine(position.line, generation: generation) }
            guard moved else { return }
            window?.makeFirstResponder(surface.textView)
        }
        pane.revealButton.target = self
        pane.revealButton.action = #selector(revealSourceInPreview(_:))
        pane.followButton.target = self
        pane.followButton.action = #selector(togglePreviewFollow(_:))
        if format == .json || format == .jsonc {
            pane.structure?.onCopyJSONPointer = { [weak self] in self?.performJSONNavigation(.copy) }
            if !readOnlyPresentation {
                pane.structure?.canRenameProperty = { [weak self] in self?.canRenameJSONProperty == true }
                pane.structure?.onRenameProperty = { [weak self] in self?.renameJSONProperty(nil) }
            }
        }
        if format == .xml {
            pane.structure?.selectedValueMenuItem = { [weak self] in
                guard let self, !closing, navigationChoice == nil, xmlXPathSelection != nil else { return nil }
                return BrowserMenus.item("Copy Element XPath", #selector(copyElementXPath(_:)), target: self)
            }
        }
        if format == .toml {
            pane.structure?.selectedValueMenuItem = { [weak self] in
                guard let self, !closing, navigationChoice == nil, tomlPathSelection != nil else { return nil }
                return BrowserMenus.item("Copy TOML Key Path", #selector(copyTOMLKeyPath(_:)), target: self)
            }
        }
        if format == .propertyList, !readOnlyPresentation {
            pane.structure?.selectedValueMenuItem = { [weak self] in
                guard let self, let target = selectedPropertyListBoolean else { return nil }
                let item = BrowserMenus.item(target.action, #selector(togglePropertyListBoolean(_:)), target: self)
                item.representedObject = PropertyListBooleanCommand(value: target, generation: surface.generation)
                return item
            }
        }
        replaceDocumentPreview(with: pane, animated: animated)
        surface.documentPreview = (format, { [weak self, weak pane] value, generation in
            pane?.present(value, for: generation, lineChanges: self?.surface.unsavedLineChanges)
            self?.scrollSourceIntoPreview()
        })
        updatePreviewFollow()
        updateDocumentPreviewButton(shown: true)
        window?.recalculateKeyViewLoop()
        surface.onPresentationOptionsChanged?()
    }

    var canRevealSourceInPreview: Bool {
        !closing && navigationChoice == nil && window?.isKeyWindow == true && window?.attachedSheet == nil
            && surface.canGoToLine && surface.textView.selectedRanges.count == 1
            && (window?.firstResponder as? NSTextView)?.hasMarkedText() != true
            && documentViewport?.preview?.canNavigate == true
    }

    @objc func revealSourceInPreview(_ sender: Any?) {
        guard canRevealSourceInPreview, let preview = documentViewport?.preview else { return }
        let offset = surface.textView.selectedRange().location
        guard let cursor = surface.lineIndex?.location(at: offset) else { return }
        guard preview.reveal(sourceLine: cursor.line, sourceOffset: offset, generation: surface.generation) else {
            if preview.format == .notebook { reportNavigation("Place the cursor inside a notebook cell to show its source in Preview.") }
            return
        }
        window?.makeFirstResponder(preview.focusTarget)
    }

    @objc func goToPreviewSource(_ sender: Any?) {
        guard canNavigateEditorAreas else { return }
        documentViewport?.preview?.goToSelectedSource()
    }

    @objc func copyStyledPreviewText(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let pane = documentViewport?.preview else { return }
        reportNavigation(pane.copyStyledText(to: .general) ? "Copied styled preview text." : "Could not copy the styled selection.")
    }

    @objc func discloseStructureBranches(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let action = EditorStructureOutline.Disclosure(rawValue: sender.tag) else { return }
        documentViewport?.preview?.structure?.changeDisclosure(action)
    }

    @objc func togglePreviewFollow(_ sender: Any?) {
        guard !closing, documentViewport?.preview != nil, window?.isKeyWindow == true,
              window?.attachedSheet == nil, !surface.textView.hasMarkedText() else {
            (sender as? NSButton)?.state = previewFollowsSource ? .on : .off
            return
        }
        previewFollowsSource.toggle()
        updatePreviewFollow()
    }

    func updatePreviewFollow() {
        documentViewport?.preview?.setFollowsSource(previewFollowsSource)
        surface.onViewportChanged = nil
        if previewFollowsSource {
            surface.onViewportChanged = { [weak self] in self?.scrollSourceIntoPreview() }
            scrollSourceIntoPreview()
        }
    }

    func scrollSourceIntoPreview() {
        guard previewFollowsSource, !closing, window?.attachedSheet == nil,
              let pane = documentViewport?.preview, pane.canNavigate, !surface.textView.hasMarkedText(),
              surface.presentedGeneration == surface.generation, let line = surface.scrollAnchor()?.line else { return }
        pane.follow(sourceLine: line + 1, sourceOffset: surface.lineIndex?.start(ofLine: line + 1),
                    generation: surface.generation)
    }

    func replaceDocumentPreview(with next: EditorDocumentPreviewPane?, animated: Bool) {
        guard let viewport = documentViewport else { return }
        if let preview = viewport.preview, let focused = window?.firstResponder as? NSView, focused.isDescendant(of: preview) {
            window?.makeFirstResponder(surface.textView)
        }
        viewport.install(next, animated: animated)
    }

    func hideDocumentPreview(refresh: Bool, animated: Bool = false) {
        guard documentViewport?.preview != nil else { return }
        surface.documentPreview = nil
        surface.onViewportChanged = nil
        replaceDocumentPreview(with: nil, animated: animated)
        updateDocumentPreviewButton(shown: false)
        window?.recalculateKeyViewLoop()
        if refresh { surface.onPresentationOptionsChanged?() }
    }

    func updateDocumentPreviewButton(shown: Bool) {
        documentPreviewButton.state = shown ? .on : .off
        let view = ownMenu?.item(withTitle: "View")?.submenu
        view?.item(withTitle: "Follow Source Scroll")?.isHidden = !shown
        view?.item(withTitle: "Structure Branches")?.isHidden = !shown || documentViewport?.preview?.structure == nil
        ownMenu?.item(withTitle: "Edit")?.submenu?.item(withTitle: "Copy Styled Preview Text")?.isHidden =
            !shown || documentViewport?.preview?.supportsStyledCopy != true
        if let view { updateEditorFocusItems(in: view, showsPreview: shown) }
        let go = ownMenu?.item(withTitle: "Go")?.submenu
        go?.item(withTitle: "Show in Preview")?.isHidden = !shown
        go?.item(withTitle: "Go to Source")?.isHidden = !shown
        let title = (shown ? "Hide " : "Show ") + (documentPreviewFormat?.title ?? "Document Preview")
        documentPreviewButton.toolTip = title
        documentPreviewButton.setAccessibilityLabel(title)
        documentPreviewButton.setAccessibilityHelp(documentPreviewFormat == .html ? "Shows the draft's text and structure without external resources." : nil)
    }

    func updateEditorFocusItems(in view: NSMenu, showsPreview: Bool) {
        for item in view.items where item.action == #selector(moveEditorFocus(_:)) {
            if item.tag == EditorJumpDirection.previous.rawValue {
                item.title = "Focus Previous Editor Area"
                item.isHidden = !showsPreview
            } else {
                item.title = showsPreview ? "Focus Next Editor Area" : "Switch Between Sidebar and Text"
                item.isHidden = !showsPreview && fileSidebar == nil
            }
        }
    }

    @objc func changeLanguage(_ sender: Any?) {
        let values = TextSyntaxLanguage.allCases
        guard values.indices.contains(language.indexOfSelectedItem) else { return }
        closeContextPopover()
        surface.setEditingLanguage(values[language.indexOfSelectedItem])
        updateLanguageCommands()
        onLanguage?(values[language.indexOfSelectedItem])
    }
}


@MainActor final class EditorSchemaDetails: NSViewController {
    let generation: UUID
    let selection: NSRange

    init(_ details: LocalJSONSchemaCompletion.Details, generation: UUID, selection: NSRange) {
        self.generation = generation
        self.selection = selection
        super.init(nibName: nil, bundle: nil)
        let width = InterfaceMetrics.points(308), inset = InterfaceMetrics.points(13)
        let heading = NSTextField(labelWithString: "Schema Details")
        heading.font = InterfaceMetrics.font(13, weight: .semibold)

        func label(_ text: String, secondary: Bool = false, maximumLines: Int = 2) -> NSTextField {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = InterfaceMetrics.font(12)
            field.textColor = secondary ? .secondaryLabelColor : .labelColor
            field.preferredMaxLayoutWidth = width - 2 * inset
            field.maximumNumberOfLines = maximumLines
            field.lineBreakMode = .byTruncatingTail
            field.toolTip = text
            return field
        }
        let pointer = String(String.UnicodeScalarView(details.pointer.unicodeScalars.prefix(300).map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        }))
        var rows = [heading, label(pointer.isEmpty ? "Document Root" : pointer, secondary: true)]
        if details.deprecated { rows.append(label("Deprecated")) }
        if let summary = details.summary { rows.append(label(summary, maximumLines: 6)) }
        if !details.types.isEmpty { rows.append(label("Declared type · " + details.types.joined(separator: " or "))) }
        if let value = details.declaredDefault { rows.append(label("Default · " + value, maximumLines: 3)) }

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = InterfaceMetrics.points(6)
        let height = stack.fittingSize.height + 2 * inset
        view = NSView(frame: .init(x: 0, y: 0, width: width, height: height))
        view.setAccessibilityIdentifier("editor-schema-details")
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: inset),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -inset)
        ])
    }

    required init?(coder: NSCoder) { nil }
}
