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
    func menuNeedsUpdate(_ menu: NSMenu) {
        let git = menu.items.first { $0.identifier == BrowserMenus.gitSectionIdentifier }
        git?.isHidden = fileSidebar?.files?.currentHistoryFile == nil && gitLineReview?.isAvailable != true
    }
    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        guard !closing, window?.isKeyWindow == true else { return false }
        switch item.action {
        case #selector(chooseIndentation(_:)):
            guard let choice = EditorIndentationChoice(rawValue: item.tag) else { return false }
            (item as? NSMenuItem)?.state = !surface.usesProjectIndentation && surface.indentationChoice == choice ? .on : .off
            return canChangeDraftOptions && (choice != .matchFile || surface.detectedFileIndentation != nil)
        case #selector(chooseProjectIndentation(_:)):
            (item as? NSMenuItem)?.state = surface.usesProjectIndentation ? .on : .off
            return canChangeDraftOptions && diskComparisonSource?()?.localURL != nil
        case #selector(applyProjectWhitespace(_:)):
            return canChangeDraftOptions && diskComparisonSource?()?.localURL != nil
                && surface.textView.selectedRanges.count == 1
        case #selector(convertIndentation(_:)):
            return canChangeDraftOptions && surface.lineCommands.canPerform
                && EditorIndentationConversion(rawValue: item.tag) != nil
        case #selector(chooseLineEnding(_:)):
            guard let item = item as? NSMenuItem, let ending = TextDocumentFormat.LineEnding(rawValue: item.tag) else { return false }
            item.state = surface.documentFormat.lineEnding == ending ? .on : .off
            return canChangeDraftOptions && surface.canChooseLineEnding
        case #selector(toggleWhitespaceMarks(_:)):
            (item as? NSMenuItem)?.state = surface.showsWhitespaceMarks ? .on : .off
            return window?.attachedSheet == nil && !surface.textView.hasMarkedText()
        case #selector(showDocumentStatistics(_:)): return canShowDocumentStatistics
        case #selector(toggleDocumentPreview(_:)):
            (item as? NSMenuItem)?.state = documentViewport?.preview != nil ? .on : .off
            return documentPreviewFormat != nil && window?.attachedSheet == nil && !surface.textView.hasMarkedText()
        case #selector(reviewMarkdownLinks(_:)):
            return selectedSyntaxLanguage == .markdown && canChooseNavigationTarget && surface.canGoToLine && !surface.textView.hasMarkedText()
        case #selector(reviewStringCatalog(_:)):
            return supportsStringCatalogReview && canChooseNavigationTarget && surface.canGoToLine && !surface.textView.hasMarkedText()
        case #selector(togglePreviewFollow(_:)):
            (item as? NSMenuItem)?.state = previewFollowsSource ? .on : .off
            return documentViewport?.preview != nil && window?.attachedSheet == nil && !surface.textView.hasMarkedText()
        case #selector(discloseStructureBranches(_:)):
            guard canNavigateEditorAreas, let action = EditorStructureOutline.Disclosure(rawValue: item.tag) else { return false }
            return documentViewport?.preview?.structure?.canChangeDisclosure(action) == true
        case #selector(revealSourceInPreview(_:)): return canRevealSourceInPreview
        case #selector(goToPreviewSource(_:)): return canNavigateEditorAreas && documentViewport?.preview?.canGoToSource == true
        case #selector(copyStyledPreviewText(_:)):
            guard canNavigateEditorAreas, let pane = documentViewport?.preview else { return false }
            return window?.firstResponder === pane.reading.textView && pane.canCopyStyledText
        case #selector(renameJSONProperty(_:)): return canRenameJSONProperty
        case #selector(findMatchingJSONProperties(_:)):
            return canUseJSONPointer && window?.firstResponder === surface.textView
        case #selector(changeCodeFold(_:)):
            guard canChooseNavigationTarget, let command = CodeFoldingCommand(rawValue: item.tag) else { return false }
            switch command {
            case .fold: return surface.canSetSelectedBlock(folded: true)
            case .unfold: return surface.canSetSelectedBlock(folded: false)
            case .unfoldAll: return surface.hasFoldedCode
            case .foldTopLevel: return surface.canFoldTopLevelBlocks
            }
        case #selector(toggleVisibleScopeFold(_:)):
            let fold = surface.scrollContext?.fold
            (item as? NSMenuItem)?.title = fold?.collapsed == true ? "Unfold Visible Block" : "Fold Visible Block"
            return window?.attachedSheet == nil && !surface.textView.hasMarkedText() && fold != nil
        case #selector(toggleEditorSidebar(_:)):
            (item as? NSMenuItem)?.state = fileSidebar?.isShown == true ? .on : .off
            return fileSidebar?.canToggle == true
        case #selector(moveEditorFocus(_:)):
            return canNavigateEditorAreas && (documentViewport?.preview != nil || fileSidebar?.canToggle == true)
        case #selector(showSidebarMode(_:)), #selector(revealCurrentFile(_:)): return fileSidebar?.canToggle == true
        case #selector(findProjectFile(_:)), #selector(findProjectText(_:)), #selector(findProjectDeclarations(_:)):
            return fileSidebar?.canToggle == true
        case #selector(findSelectedFolderText(_:)):
            let available = fileSidebar?.isShown == true && fileSidebar?.files?.canFindInSelectedFolder == true
            (item as? NSMenuItem)?.isHidden = !available
            return available
        case #selector(goToVisibleScope(_:)):
            return surface.scrollContext != nil && window?.attachedSheet == nil && surface.canGoToLine
        case #selector(chooseVisibleScope(_:)): return canChooseVisibleScope
        case #selector(goToDelimitedCell(_:)), #selector(copyDelimitedCellAddress(_:)):
            (item as? NSMenuItem)?.isHidden = documentPreviewFormat?.delimiter == nil
            return documentPreviewFormat?.delimiter != nil && canChooseNavigationTarget && surface.canGoToLine
                && surface.textView.selectedRanges.count == 1 && !surface.textView.hasMarkedText()
        case #selector(findMatchingDelimitedCells(_:)):
            (item as? NSMenuItem)?.isHidden = documentPreviewFormat?.delimiter == nil
            return documentPreviewFormat?.delimiter != nil && canChooseNavigationTarget && surface.canGoToLine
                && window?.firstResponder === surface.textView && surface.textView.selectedRanges.count == 1
                && !surface.textView.hasMarkedText()
        case #selector(copyNotebookCellSource(_:)):
            (item as? NSMenuItem)?.isHidden = documentPreviewFormat != .notebook
            return canChooseNavigationTarget && notebookCellSelection != nil
        case #selector(editDelimitedRow(_:)), #selector(editDelimitedColumn(_:)), #selector(renameDelimitedHeading(_:)):
            return canEditDelimitedTable && window?.firstResponder === surface.textView
        case #selector(performJSONPointer(_:)):
            let menu = item as? NSMenuItem
            let copying = menu?.tag == JSONNavigationAction.copy.rawValue
            if selectedSyntaxLanguage == .jsonLines {
                menu?.title = copying ? "Copy Record JSON Pointer" : "Go to JSON Pointer in Record…"
                return canUseJSONRecordPointer
            }
            menu?.title = copying ? "Copy JSON Pointer" : "Go to JSON Pointer…"
            return copying ? canCopyJSONPointer : canUseJSONPointer
        case #selector(followJSONDocumentReference(_:)):
            updateJSONReferenceCommand(item as? NSMenuItem, following: true)
            return canUseJSONPointer || canUseJSONRecordPointer || canFollowYAMLDocumentReference
        case #selector(findJSONPointerReferences(_:)):
            updateJSONReferenceCommand(item as? NSMenuItem, following: false)
            return canUseJSONPointer || canUseJSONRecordPointer
        case #selector(goToIssue(_:)), #selector(openIssues(_:)): return canGoToIssue
        case #selector(checkXMLTags(_:)): return currentXMLTagOutline != nil
        case #selector(copyElementXPath(_:)):
            (item as? NSMenuItem)?.isHidden = selectedSyntaxLanguage != .xml
            return !closing && navigationChoice == nil && xmlXPathSelection != nil
        case #selector(copyTOMLKeyPath(_:)):
            (item as? NSMenuItem)?.isHidden = selectedSyntaxLanguage != .toml
            return !closing && navigationChoice == nil && tomlPathSelection != nil
        case #selector(goToTOMLKeyPath(_:)): return canGoToSourceReference(in: .toml)
        case #selector(goToElementXPath(_:)): return canGoToSourceReference(in: .xml)
        case #selector(goToXMLElementID(_:)):
            (item as? NSMenuItem)?.isHidden = !supportsXMLReferenceNavigation
            return supportsXMLReferenceNavigation && canGoToSourceReference(in: .xml)
        case #selector(goToSubtitleTime(_:)):
            let subtitle = EditorSubtitleSyntax.Format(selectedSyntaxLanguage) != nil
            (item as? NSMenuItem)?.isHidden = !subtitle
            return subtitle && canGoToSourceReference(in: selectedSyntaxLanguage)
        case #selector(copyCitationKey(_:)):
            (item as? NSMenuItem)?.isHidden = selectedSyntaxLanguage != .bibtex
            return selectedCitationKey != nil
        case #selector(renameXMLElement(_:)): return canRenameXMLElement && surface.selectedXMLTagRename != nil
        case #selector(renameYAMLAnchor(_:)): return canRenameYAMLAnchor
        case #selector(renameTOMLKey(_:)): return canRenameTOMLKey
        case #selector(shiftSubtitleTimings(_:)):
            (item as? NSMenuItem)?.isHidden = EditorSubtitleSyntax.Format(selectedSyntaxLanguage) == nil
            return canShiftSubtitleTimings
        case #selector(copyInOtherSubtitleFormat(_:)):
            if let menu = item as? NSMenuItem { updateSubtitleCopyCommand(menu) }
            return canCopySubtitleFormat
        case #selector(insertMissingXMLClosingTag(_:)): return missingXMLClosingTag != nil && surface.lineCommands.canPerform
        case #selector(togglePropertyListBoolean(_:)): return selectedPropertyListBoolean != nil
        case #selector(visitOutlineItem(_:)):
            guard canChooseNavigationTarget, let tag = (item as? NSMenuItem)?.tag,
                  let direction = EditorJumpDirection(rawValue: tag) else { return false }
            return surface.adjacentOutlineEntry(toward: direction) != nil
        case #selector(goToEnclosingScope(_:)):
            return canChooseNavigationTarget && surface.enclosingOutlineEntry != nil
        case #selector(goToTaskComment(_:)):
            return canChooseNavigationTarget && surface.canGoToLine && surface.textView.selectedRanges.count == 1
                && selectedSyntaxLanguage.map(EditorTaskComments.supports) == true
        case #selector(goToLastEdit(_:)):
            return window?.attachedSheet == nil && surface.canGoToLastEdit
                && (window?.firstResponder as? NSTextView)?.hasMarkedText() != true
        case #selector(toggleLineBookmark(_:)):
            let line = surface.bookmarkCaretLine
            (item as? NSMenuItem)?.state = line.map { surface.hasBookmark(on: $0) } == true ? .on : .off
            return canChooseNavigationTarget && line != nil
        case #selector(chooseLineBookmark(_:)):
            return canChooseNavigationTarget && !surface.bookmarkedLines.isEmpty
        case #selector(visitLineBookmark(_:)):
            guard canChooseNavigationTarget, let tag = (item as? NSMenuItem)?.tag,
                  let direction = EditorJumpDirection(rawValue: tag) else { return false }
            return surface.bookmarkLine(toward: direction) != nil
        case #selector(findLocalDeclaration(_:)):
            let menu = item as? NSMenuItem
            switch selectedSyntaxLanguage {
            case .yaml:
                menu?.title = "Go to YAML Anchor"
                return canChooseNavigationTarget && surface.canFollowYAMLAlias
            case .markdown:
                menu?.title = "Go to Linked Heading"
                return canChooseNavigationTarget && surface.lineCommands.canFollowMarkdownHeading
            case .html:
                menu?.title = "Go to HTML Link Target"
                return canFollowDraftReference
            case .xml where supportsXMLReferenceNavigation:
                menu?.title = "Go to Referenced XML Element"
                return canFollowDraftReference
            case .css, .scss, .less:
                menu?.title = "Go to CSS Custom Property"
                return canFollowDraftReference
            case .httpRequest:
                menu?.title = "Go to HTTP Variable Declaration"
                return canFollowDraftReference
            case .dotenv:
                menu?.title = "Go to Environment Variable Declaration"
                return canFollowDraftReference
            case .dockerfile:
                menu?.title = "Go to Docker Stage"
                return canFollowDraftReference
            case .makefile:
                menu?.title = "Go to Makefile Target"
                return canFollowDraftReference
            case .ninja:
                menu?.title = "Go to Ninja Rule"
                return canFollowDraftReference
            case .nginx:
                menu?.title = "Go to nginx Upstream"
                return canFollowDraftReference
            case .starlark where hasBazelLabelAtCaret:
                menu?.title = "Go to Bazel Target"
                return canFollowDraftReference
            case .hcl where hasHCLReferenceAtCaret:
                menu?.title = "Go to HCL Value Declaration"
                return canFollowDraftReference
            case .vhdl:
                menu?.title = "Find VHDL Declaration"
                return canFollowDraftReference
            default:
                menu?.title = "Find Declaration in This File"
                return supportsJSONFormatting ? canUseJSONPointer : canChooseNavigationTarget && surface.canFindDeclaration
            }
        case #selector(findHTMLAnchorLinks(_:)):
            return selectedSyntaxLanguage == .html && canFollowDraftReference
        case #selector(findXMLElementReferences(_:)):
            (item as? NSMenuItem)?.isHidden = !supportsXMLReferenceNavigation
            return supportsXMLReferenceNavigation && canFollowDraftReference
        case #selector(findCSSCustomPropertyReferences(_:)):
            return selectedSyntaxLanguage?.isStylesheet == true && canFollowDraftReference
        case #selector(findHTTPVariableReferences(_:)):
            return selectedSyntaxLanguage == .httpRequest && canFollowDraftReference
        case #selector(findDotEnvVariableReferences(_:)):
            return selectedSyntaxLanguage == .dotenv && canFollowDraftReference
        case #selector(findProtobufType(_:)), #selector(findProtobufTypeReferences(_:)):
            return selectedSyntaxLanguage == .protobuf && canFollowDraftReference
        case #selector(findPrismaType(_:)), #selector(findPrismaTypeReferences(_:)):
            return selectedSyntaxLanguage == .prisma && canFollowDraftReference
        case #selector(findGraphQLFragment(_:)), #selector(findGraphQLFragmentSpreads(_:)):
            return selectedSyntaxLanguage == .graphql && canFollowDraftReference
        case #selector(findCMakeDefinition(_:)), #selector(findCMakeReferences(_:)):
            return selectedSyntaxLanguage == .cmake && canFollowDraftReference
        case #selector(findCargoFeature(_:)):
            return supportsCargoFeatures && canFollowDraftReference
        case #selector(findMakefileDependents(_:)):
            return selectedSyntaxLanguage == .makefile && canFollowDraftReference
        case #selector(findNinjaRuleUses(_:)):
            return selectedSyntaxLanguage == .ninja && canFollowDraftReference
        case #selector(findNginxUpstreamReferences(_:)):
            return selectedSyntaxLanguage == .nginx && canFollowDraftReference
        case #selector(findDockerStageReferences(_:)):
            return selectedSyntaxLanguage == .dockerfile && canFollowDraftReference
        case #selector(findSQLCTEDeclaration(_:)), #selector(reviewSQLStatements(_:)):
            return selectedSyntaxLanguage == .sql && canFollowDraftReference
        case #selector(showCallParameters(_:)):
            return selectedSyntaxLanguage.map(EditorCallParameterQuery.supports) == true
                && canChooseNavigationTarget && surface.canShowCallParameters
        case #selector(fillLanguageCallArguments(_:)):
            return updateCallArgumentMenu(item as? NSMenuItem).map(canFillCallArguments(for:)) == true
        case #selector(findNameInCode(_:)):
            return canChooseNavigationTarget && window?.firstResponder === surface.textView && surface.codeNameSearch() != nil
        case #selector(findYAMLAliases(_:)):
            return selectedSyntaxLanguage == .yaml && canChooseNavigationTarget && surface.canFindYAMLAliases
        case #selector(reviewYAMLAnchors(_:)):
            return selectedSyntaxLanguage == .yaml && canChooseNavigationTarget && !surface.textView.hasMarkedText()
        case #selector(reviewSystemdRelationships(_:)):
            return selectedSyntaxLanguage == .systemdUnit && canFollowDraftReference
        case #selector(findTaskfileDefinition(_:)), #selector(findTaskfileCalls(_:)), #selector(reviewTaskfileTasks(_:)):
            return supportsTaskfileNavigation && canFollowDraftReference
        case #selector(findYAMLDependency(_:)), #selector(findYAMLDependents(_:)):
            return yamlDependencyNavigation != nil && canFollowDraftReference
        case #selector(completeLocalName(_:)):
            let schema = supportsJSONFormatting
            (item as? NSMenuItem)?.title = schema ? "Complete from JSON Schema…" : "Complete Name in This File"
            return schema ? canCompleteWithJSONSchema : canChooseNavigationTarget && surface.canCompleteLocalName
        case #selector(completeProjectName(_:)):
            return supportsProjectNameCompletion && canChooseNavigationTarget
                && surface.nameCompletionInput().map { $0.scopedMembers == nil } == true
        case #selector(insertCodeSnippet(_:)):
            return canChooseNavigationTarget && surface.snippetInsertionIsAvailable
                && selectedSyntaxLanguage.map { !EditorCodeSnippet.available(for: $0).isEmpty } == true
        case #selector(insertPythonDocstring(_:)):
            (item as? NSMenuItem)?.isHidden = selectedSyntaxLanguage != .python
            return surface.pythonDocstringScope() != nil
        case #selector(replaceOccurrencesInFile(_:)): return canChooseNavigationTarget && surface.occurrenceSeed() != nil
        case #selector(findInCurrentScope(_:)): return canChooseNavigationTarget && surface.currentSearchScope != nil
        case #selector(adjustEditorSelection(_:)):
            guard let tag = (item as? NSMenuItem)?.tag, let direction = EditorSelectionAdjustment(rawValue: tag) else { return false }
            return surface.lineCommands.canAdjustSelection(direction)
        case #selector(stageSavedGitFile(_:)), #selector(unstageCurrentGitFile(_:)):
            (item as? NSMenuItem)?.isHidden = fileSidebar?.files?.currentHistoryFile == nil
            return canEditGitIndex
        case #selector(showCurrentGitHistory(_:)), #selector(chooseCurrentGitRevision(_:)), #selector(compareCurrentGitRevisions(_:)),
             #selector(chooseCurrentGitWorktree(_:)), #selector(compareEditorWithGit(_:)),
             #selector(reviewCurrentGitStagedChanges(_:)), #selector(compareCurrentGitWorkingFolder(_:)):
            let available = fileSidebar?.files?.currentHistoryFile != nil
            (item as? NSMenuItem)?.isHidden = !available
            return available && gitHistoryRequest == nil && window?.attachedSheet == nil
                && (item.action != #selector(compareEditorWithGit(_:)) || canCompareOpenBuffer)
        case #selector(showGitLineCommit(_:)):
            (item as? NSMenuItem)?.isHidden = gitLineReview?.isAvailable != true
            return gitLineReview?.canLookUp == true
        case #selector(stopGitLineCommit(_:)):
            let running = gitLineReview?.isRunning == true
            (item as? NSMenuItem)?.isHidden = !running
            return running
        case #selector(saveDocument(_:)): return saveButton.isEnabled
        case #selector(saveDocumentAs(_:)): return saveAsButton.isEnabled
        case #selector(saveTextCopy(_:)): return !textCopyButton.isHidden && textCopyButton.isEnabled
        case #selector(publishICloudCopy(_:)):
            (item as? NSMenuItem)?.isHidden = onPublishICloudCopy == nil
            return onPublishICloudCopy != nil && canPublishCloudCopy && (canPublishICloudDraft?() ?? true)
        case #selector(reviewICloudCopies(_:)):
            (item as? NSMenuItem)?.isHidden = onReviewICloudCopies == nil
            return onReviewICloudCopies != nil && canReviewCloudCopies
        case #selector(publishGoogleDriveCopy(_:)):
            (item as? NSMenuItem)?.isHidden = onPublishGoogleDriveCopy == nil
            return onPublishGoogleDriveCopy != nil && canPublishCloudCopy
        case #selector(publishConnectedDraft(_:)):
            (item as? NSMenuItem)?.isHidden = onPublishConnectedDraft == nil
            return canPublishCloudCopy && canPublishConnectedDraft?() == true
        case #selector(saveDropboxChanges(_:)):
            (item as? NSMenuItem)?.isHidden = onSaveDropboxChanges == nil
            return canPublishCloudCopy && canSaveDropboxChanges?() == true
        case #selector(saveConnectedOriginal(_:)):
            if let menu = item as? NSMenuItem {
                menu.isHidden = onSaveConnectedOriginal == nil
                if let title = connectedOriginalSaveTitle { menu.title = title }
                else if let provider = connectedOriginalSaveProvider { menu.title = "Save to \(provider) Original…" }
            }
            return canPublishCloudCopy && canSaveConnectedOriginal?() == true
        case #selector(reviewGoogleDriveCopies(_:)):
            (item as? NSMenuItem)?.isHidden = onReviewGoogleDriveCopies == nil
            return onReviewGoogleDriveCopies != nil && canReviewCloudCopies
        case #selector(showTextCopyResults(_:)): return !textCopyResultsButton.isHidden && textCopyResultsButton.isEnabled
        case #selector(reloadDocument(_:)): return reloadButton.isEnabled
        case #selector(reviewVersions(_:)): return !recoveryButton.isHidden && recoveryButton.isEnabled
        case #selector(compareChanges(_:)): return canCompare
        case #selector(compareWithDisk(_:)): return canCompare && diskComparisonSource?() != nil
        case #selector(compareWithICloudOriginal(_:)): return canCompare && iCloudComparisonSource?() != nil
        case #selector(compareWithGoogleDriveOriginal(_:)): return canCompare && googleDriveComparisonSource?() != nil
        case #selector(compareWithConnectedOriginal(_:)): return canCompare && connectedOriginalComparison?.source() != nil
        case #selector(compareWithClipboard(_:)): return canCompareClipboard
        case #selector(chooseOpenEditorComparison(_:)):
            return canCompareOpenBuffer && (openEditorComparison != nil
                || Self.openSearchDocuments(preferred: self).contains { $0 !== self && $0.canCompareOpenBuffer })
        case #selector(stopDocumentWork(_:)): return !stopButton.isHidden && stopButton.isEnabled
        case #selector(findEditorCommand(_:)): return canDiscoverCommands
        case #selector(showEditorTour(_:)): return !closing
        case #selector(findInOpenEditors(_:)), #selector(goToOpenSymbol(_:)), #selector(findOpenTaskComments(_:)),
             #selector(findOpenProblems(_:)), #selector(findCodeNameInOpenEditors(_:)):
            return canDiscoverCommands && canSearchOpenBuffer
        case #selector(goToDocumentSymbol(_:)):
            return canDiscoverCommands && canSearchOpenBuffer && surface.currentOutlineForSymbols?.value.entries.isEmpty == false
        case #selector(goToDocumentImport(_:)):
            let supported = importExtractionLanguage != nil
            (item as? NSMenuItem)?.isHidden = !supported
            return supported && canChooseNavigationTarget && surface.canGoToLine && !surface.textView.hasMarkedText()
        case #selector(showGoToLine(_:)): return surface.canGoToLine && window?.attachedSheet == nil
        case #selector(visitTextLocation(_:)):
            return EditorJumpDirection(rawValue: item.tag).map { EditorDocumentNavigation.shared.canVisit($0, from: self) } ?? false
        case #selector(visitUnsavedChange(_:)):
            return window?.isKeyWindow == true && canSearchOpenBuffer && EditorJumpDirection(rawValue: item.tag)
                .flatMap(surface.unsavedChangeLine(toward:)) != nil
        case #selector(reviewSelectedUnsavedLine(_:)):
            return canCompare && surface.selectedUnsavedLine != nil
        case #selector(chooseUnsavedChange(_:)):
            return canChooseNavigationTarget && surface.canGoToLine && surface.unsavedLineChanges?.marks.isEmpty == false
        case #selector(visitConflictMarker(_:)):
            return EditorJumpDirection(rawValue: item.tag).flatMap(conflictDestination(toward:)) != nil
        case #selector(resolveConflictMarker(_:)):
            guard !closing, surface.lineCommands.canPerform, let choice = EditorConflictMarkers.Resolution(rawValue: item.tag),
                  let block = surface.conflictMarkers?.block(containing: surface.textView.selectedRange()) else { return false }
            return choice != .base || block.base != nil
        case #selector(goToMatchingBracket(_:)):
            let markup = selectedSyntaxLanguage == .xml
            (item as? NSMenuItem)?.title = markup ? "Go to Matching Tag" : "Go to Matching Bracket"
            if markup { return canChooseNavigationTarget && surface.matchingTagOffset != nil }
            return surface.lineCommands.canNavigate && selectedSyntaxLanguage.map(EditorBracketNavigation.supports) == true
                && surface.textView.selectedRange().length <= 1
        case #selector(selectInsideBrackets(_:)):
            return surface.lineCommands.canNavigate && selectedSyntaxLanguage.map(EditorBracketNavigation.supports) == true
        case #selector(performFind(_:)):
            guard window?.isVisible == true && window?.attachedSheet == nil else { return false }
            if let preview = focusedDocumentPreview {
                guard let action = NSTextFinder.Action(rawValue: item.tag) else { return false }
                return preview.canFind(action)
            }
            return item.tag != NSTextFinder.Action.setSearchString.rawValue || surface.find.selectedQuery(allowsNewlines: true) != nil
        case #selector(findInSelection(_:)): return focusedDocumentPreview == nil && surface.find.canFindInSelection
        case #selector(chooseMonospaceFont(_:)):
            if let menuItem = item as? NSMenuItem, let family = menuItem.representedObject as? String {
                menuItem.state = surface.customFontFamily == family ? .on : .off
            }
            return !closing
        case #selector(toggleMinimapFromMenu(_:)):
            (item as? NSMenuItem)?.state = surface.showsMinimap ? .on : .off
            return !closing
        case #selector(selectNextOccurrence(_:)), #selector(selectAllOccurrences(_:)):
            return !closing && !documentWorking && !readOnlyPresentation && surface.canSelectNextOccurrence
        case #selector(removeLastOccurrence(_:)):
            return !closing && !documentWorking && !readOnlyPresentation && (surface.occurrenceSelection?.ranges.count ?? 0) >= 2
        case #selector(transformSelectedCase(_:)):
            return !closing && !readOnlyPresentation && surface.lineCommands.canPerform
                && surface.textView.selectedRange().length > 0
        case #selector(selectCodeNamesInScope(_:)):
            return !documentWorking && !readOnlyPresentation && canChooseNavigationTarget && surface.lineCommands.canSelectCodeNames
        case #selector(replaceSelectedOccurrences(_:)):
            return !documentWorking && !readOnlyPresentation && canChooseNavigationTarget
                && surface.textView.isEditable && !surface.textView.hasMarkedText() && surface.occurrenceSelection != nil
        case #selector(previewFindReplacements(_:)): return focusedDocumentPreview == nil && surface.find.canPreviewReplacements
        case #selector(performLineCommand(_:)):
            if item.tag == 16 || item.tag == 19 {
                return !closing && surface.lineCommands.canPerform && surface.textView.selectedRange().length > 0
            }
            if item.tag == 5 {
                let records = selectedSyntaxLanguage == .jsonLines
                (item as? NSMenuItem)?.title = records ? "Compact JSON Records" : "Compact JSON"
                return !closing && (supportsJSONFormatting || records) && surface.lineCommands.canPerform
            }
            if item.tag == 10 || item.tag == 14 {
                let repair = surface.issues.first?.jsonRepair
                if item.tag == 10 {
                    (item as? NSMenuItem)?.title = repair?.kind == .removeTrailingComma ? "Remove Trailing Comma" : "Repair Missing Delimiter"
                }
                return !closing && supportsJSONFormatting && surface.lineCommands.canPerform
                    && repair != nil
            }
            return !closing && surface.lineCommands.canPerform && (item.tag != 3 || lineCommentStyle != nil)
                && (![4, 9, 11, 12, 13, 15].contains(item.tag) || supportsJSONFormatting)
        case #selector(formatJSONAndSave(_:)): return canFormatJSONAndSave
        case #selector(formatToolchainDraft(_:)): return canFormatToolchainDraft
        case #selector(formatToolchainSelection(_:)): return canFormatToolchainSelection
        case #selector(checkWithClangStandard(_:)):
            return offersClangStandard && selectedToolchainSyntaxCheck.map { canCheckDocumentSyntax($0.rawValue) } == true
        case #selector(checkWithPythonGrammar(_:)):
            return selectedToolchainSyntaxCheck == .python && canCheckDocumentSyntax(EditorToolchainSyntaxCheck.python.rawValue)
        case #selector(checkWithSwiftLanguageMode(_:)):
            return selectedToolchainSyntaxCheck == .swift && canCheckDocumentSyntax(EditorToolchainSyntaxCheck.swift.rawValue)
        case #selector(checkAsJavaScriptModule(_:)):
            return supportsJavaScriptModuleCheck && canCheckDocumentSyntax(EditorToolchainSyntaxCheck.javaScriptModule.rawValue)
        case #selector(checkDocumentSyntax(_:)):
            if item.tag == 0, let check = toolbarSyntaxCheck, check.tag == 0 {
                (item as? NSMenuItem)?.title = check.title
            }
            return canCheckDocumentSyntax(item.tag)
        case #selector(sortDelimitedRows(_:)), #selector(moveDelimitedColumn(_:)): return canEditDelimitedTable
        case #selector(completeWithJSONSchema(_:)):
            return canCompleteWithJSONSchema
        case #selector(showJSONSchemaDetails(_:)):
            return canInspectJSONSchema
        case #selector(forgetJSONSchema(_:)):
            return canChooseNavigationTarget && jsonSchemaSnapshot != nil
        case #selector(surroundSelection(_:)):
            return !closing && surface.lineCommands.canPerform && surface.textView.selectedRange().length > 0
                && EditorSurroundingPair(rawValue: item.tag) != nil
        case #selector(insertHTMLTag(_:)):
            guard let item = item as? NSMenuItem, item.representedObject is String else { return false }
            return canInsertHTMLTag && (item.menu === htmlTagPicker.menu || surface.lineCommands.canPerform)
        case #selector(formatMarkup(_:)):
            if selectedSyntaxLanguage == .html {
                guard let item = item as? NSMenuItem, let style = EditorMarkdownFormat(rawValue: item.tag) else { return false }
                return !style.key.isEmpty && canInsertHTMLTag && surface.lineCommands.canPerform
            }
            return hasMarkdownFormattingSelection && (isMarkdownStyleMenu(item) || surface.lineCommands.canPerform)
        case #selector(insertMarkupLink(_:)):
            return navigationChoice == nil && markupLinkStyle != nil
                && (isMarkupToolbarMenu(item) || surface.lineCommands.canPerform)
        case #selector(setMarkdownBlockStyle(_:)):
            return canFormatMarkdown && (isMarkdownStyleMenu(item) || surface.lineCommands.canPerform)
                && EditorMarkdownBlockStyle(rawValue: item.tag) != nil
        case #selector(toggleMarkdownTask(_:)):
            return canFormatMarkdown && (isMarkdownStyleMenu(item) || surface.lineCommands.canPerform)
        case #selector(editMarkdownTable(_:)):
            guard canFormatMarkdown, isMarkdownStyleMenu(item) || surface.lineCommands.canPerform,
                  let action = EditorMarkdownTableAction(rawValue: item.tag) else { return false }
            if action.alignment != nil { return true }
            return (surface.textView.selectedRange().length == 0) == (action == .insert)
        default: return true
        }
    }
    var canDiscoverCommands: Bool {
        !closing && window?.isVisible == true && window?.attachedSheet == nil
    }
    var canCompare: Bool {
        !closing && !readOnlyPresentation && !documentWorking && captureComparison != nil && window?.isVisible == true
            && window?.attachedSheet == nil && !surface.textView.hasMarkedText()
    }
    @objc func compareChanges(_ sender: Any?) {
        guard window?.isKeyWindow == true else { return }
        savedComparison()?.present()
    }
    func savedComparison() -> EditorComparisonWindow? {
        guard canCompare, let parent = window, let captureComparison, let settings = commandDiscoverySettings else { return nil }
        if let comparison, !comparison.closed { return comparison }
        let held = EditorComparisonWindow(relativeTo: parent, settings: settings,
            pointSize: surface.textView.font?.pointSize ?? 13, capture: captureComparison)
        comparison = held
        held.didClose = { [weak self, weak held] in
            if self?.comparison === held { self?.comparison = nil }
        }
        return held
    }
    @objc func toggleWhitespaceMarks(_ sender: Any?) {
        guard window?.isKeyWindow == true, window?.attachedSheet == nil, !surface.textView.hasMarkedText() else { return }
        surface.setWhitespaceMarks(!surface.showsWhitespaceMarks)
    }

    @objc func chooseOpenEditorComparison(_ sender: Any?) {
        guard window?.isKeyWindow == true, canCompareOpenBuffer else { return }
        if let openEditorComparison, !openEditorComparison.closed { openEditorComparison.present(); return }
        openSearch.present(.compare)
    }
    @objc func compareWithDisk(_ sender: Any?) { presentFileComparison(.disk) }
    @objc func compareWithICloudOriginal(_ sender: Any?) { presentFileComparison(.iCloudOriginal) }
    @objc func compareWithGoogleDriveOriginal(_ sender: Any?) { presentFileComparison(.googleDriveOriginal) }
    @objc func compareWithConnectedOriginal(_ sender: Any?) {
        if let connected = connectedOriginalComparison { presentFileComparison(.connectedOriginal(connected.provider)) }
    }

    func presentFileComparison(_ kind: FileComparisonKind) {
        guard window?.isKeyWindow == true, canCompare, let parent = window,
              let settings = commandDiscoverySettings else { return }
        let candidate = switch kind {
        case .disk: diskComparisonSource?()
        case .iCloudOriginal: iCloudComparisonSource?()
        case .googleDriveOriginal: googleDriveComparisonSource?()
        case .connectedOriginal: connectedOriginalComparison?.source()
        }
        guard let source = candidate else { return }
        if let existing = fileComparisons[kind], !existing.view.closed {
            if existing.source.reference == source.reference, existing.source.draftBinding == source.draftBinding {
                existing.view.present()
            }
            else {
                Task { @MainActor [weak self] in
                    await existing.view.closeAndDrain()
                    self?.presentFileComparison(kind)
                }
            }
            return
        }
        let labels: EditorComparisonWindow.Labels = switch kind {
        case .disk:
            .init(title: "Compare with File on Disk", source: source.name, left: "File on Disk",
                right: "Editor Buffer", detail: "Review the file as it is on disk alongside your current editor text.", refresh: "Refresh")
        case .iCloudOriginal:
            .init(title: "Compare with iCloud Original", source: source.name, left: "iCloud Original on This Mac",
                right: "Local Editor Draft", detail: "Refresh rereads the selected original and the draft. macOS may download the original.",
                refresh: "Refresh")
        case .googleDriveOriginal:
            .init(title: "Compare with Google Drive Original", source: source.name, left: "Google Drive Original",
                right: "Local Editor Draft", detail: "Refresh checks the current listed version and your editor buffer.", refresh: "Refresh")
        case .connectedOriginal(let provider):
            .init(title: "Compare with \(provider) Original", source: source.name, left: "\(provider) Original",
                right: "Local Editor Draft", detail: "Refresh checks the current listed version and your editor buffer.", refresh: "Refresh")
        }
        let held = EditorComparisonWindow(relativeTo: parent, settings: settings,
            pointSize: surface.textView.font?.pointSize ?? 13, labels: labels, capture: source.capture)
        fileComparisons[kind] = (source, held)
        held.didClose = { [weak self, weak held] in
            if self?.fileComparisons[kind]?.view === held { self?.fileComparisons[kind] = nil }
        }
        held.present()
    }
    func compareOpenBuffers(_ origin: EditorOpenSearch.Reference, with candidate: EditorOpenSearch.Reference,
                            editor: NativeTextEditorWindow) {
        guard editor !== self, canCompareOpenBuffer, editor.canCompareOpenBuffer,
              origin == openEditorReference, candidate == editor.openEditorReference,
              let parent = window, parent.isKeyWindow, let settings = commandDiscoverySettings,
              openEditorComparison == nil else { return }
        let left = comparisonSide(), right = editor.comparisonSide()
        var initial: EditorComparisonCapture? = .init(left: left, right: right)
        func description(_ ref: EditorOpenSearch.Reference) -> String {
            guard origin.name == candidate.name, !ref.context.isEmpty else { return ref.name }
            return ref.context
        }
        let held = EditorComparisonWindow(relativeTo: parent, settings: settings,
            pointSize: surface.textView.font?.pointSize ?? 13,
            labels: .init(title: "Compare Open Editors", source: "Open editor buffers", left: description(origin),
                right: description(candidate), detail: "Includes unsaved text from the two selected editors.",
                refresh: "Refresh Current Buffers")) { [weak self, weak editor] in
            if let captured = initial { initial = nil; return captured }
            guard let self, let editor, canCompareOpenBuffer, editor.canCompareOpenBuffer,
                  origin.identifies(openEditorReference), candidate.identifies(editor.openEditorReference) else {
                throw EditorComparisonLoadFailure.unavailable("One of these editors closed, moved or is busy.")
            }
            return .init(left: comparisonSide(), right: editor.comparisonSide())
        }
        openEditorComparison = held
        held.didClose = { [weak self, weak held] in
            if self?.openEditorComparison === held { self?.openEditorComparison = nil }
        }
        held.present()
    }
    func comparisonSide() -> EditorComparisonCapture.Side {
        .init(text: surface.textView.string, format: surface.documentFormat, language: selectedSyntaxLanguage ?? .plain,
            editor: editableBufferIdentity)
    }

    var canCompareClipboard: Bool {
        canCompareOpenBuffer && surface.textView.selectedRanges.count == 1
            && capturedComparisons[.clipboard]?.canPresentCapture != false
    }

    @objc func compareWithClipboard(_ sender: Any?) {
        guard canCompareClipboard, window?.isKeyWindow == true else { return }
        let editor = surface.textView
        let selection = editor.selectedRange()
        let source = editor.string
        guard let range = Range(selection, in: source) else { return }
        let text = selection.length == 0 ? source : String(source[range])
        guard let clipboard = clipboardTextForComparison(), !clipboard.isEmpty else {
            reportNavigation("Copy plain text before starting a clipboard comparison.")
            return
        }
        let maximumBytes = TextDocumentValue.maximumBytes
        guard clipboard.utf8.prefix(maximumBytes + 1).count <= maximumBytes,
              text.utf8.prefix(maximumBytes + 1).count <= maximumBytes else {
            reportNavigation("Clipboard comparisons can read up to 1 MiB from each side. Copy or select a smaller section.")
            return
        }
        let scope = selection.length == 0 ? "Editor Buffer" : "Selected Text"
        let labels = EditorComparisonWindow.Labels(title: "Compare with Clipboard", source: openSearchName,
            left: "Clipboard", right: scope, detail: "Captured when you chose Compare with Clipboard.", refresh: nil)
        let capture = EditorComparisonCapture(baseline: clipboard, current: text,
            format: .init(bom: false, lineEnding: .lf), language: selectedSyntaxLanguage ?? .plain)
        presentCapturedComparison(capture, kind: .clipboard, labels: labels)
    }

    func showReplacementPreview(_ plan: EditorFindReplacement) -> Bool {
        let count = plan.count.formatted() + (plan.count == 1 ? " replacement" : " replacements")
        let labels = EditorComparisonWindow.Labels(title: "Preview Replacements", source: openSearchName,
            left: "Current Text", right: "After Replacements", detail: "\(count) in the captured draft.", refresh: nil)
        let capture = EditorComparisonCapture(baseline: plan.original, current: plan.value.text,
            format: plan.value.format, language: selectedSyntaxLanguage ?? .plain)
        return presentCapturedComparison(capture, kind: .replacements, labels: labels)
    }

    @discardableResult private func presentCapturedComparison(_ capture: EditorComparisonCapture,
        kind: CapturedComparison, labels: EditorComparisonWindow.Labels) -> Bool {
        guard !closing, let parent = window, parent.isKeyWindow, parent.attachedSheet == nil,
              let settings = commandDiscoverySettings else { return false }
        if let comparison = capturedComparisons[kind], !comparison.closed {
            return comparison.present(capture, labels: labels)
        }
        let comparison = EditorComparisonWindow(relativeTo: parent, settings: settings,
            pointSize: surface.textView.font?.pointSize ?? 13, labels: labels) {
            throw EditorComparisonLoadFailure.unavailable("Open this comparison from the editor to capture the current text.")
        }
        capturedComparisons[kind] = comparison
        comparison.didClose = { [weak self, weak comparison] in
            if self?.capturedComparisons[kind] === comparison { self?.capturedComparisons[kind] = nil }
        }
        return comparison.present(capture)
    }

    func clipboardTextForComparison() -> String? {
        #if DEBUG
        if let readClipboardForComparisonVerification { return readClipboardForComparisonVerification() }
        #endif
        let board = NSPasteboard.general
        let revision = board.changeCount
        let text = board.string(forType: .string)
        return board.changeCount == revision ? text : nil
    }
    var commandDiscoverySettings: BrowserSettings? { keyboardSettings ?? InterfacePresentation.shared.settings }
    func discoverableCommands() -> [(NSMenuItem, String)] {
        guard let ownMenu else { return [] }
        if let file = ownMenu.item(withTitle: "File")?.submenu { menuNeedsUpdate(file) }
        func commands(in menu: NSMenu, category: String, depth: Int) -> [(NSMenuItem, String)] {
            guard depth < 4 else { return [] }
            return menu.items.filter { !$0.isHidden && !$0.isSeparatorItem }.flatMap { item in
                if let submenu = item.submenu {
                    return commands(in: submenu, category: category + " › " + item.title, depth: depth + 1)
                }
                return item.action == nil ? [] : [(item, category)]
            }
        }
        return ownMenu.items.filter { ["File", "Edit", "View", "Go", "Window"].contains($0.title) }.flatMap { section in
            section.submenu.map { commands(in: $0, category: section.title, depth: 0) } ?? []
        }
    }
    @objc func findEditorCommand(_ sender: Any?) { if !closing { commandFinder.present() } }

    @objc func showEditorTour(_ sender: Any?) {
        guard !closing else { return }
        EditorTourController.shared.show(settings: commandDiscoverySettings, owner: window)
    }

    @objc func toggleWrapLinesFromMenu(_ sender: Any?) {
        guard !closing else { return }
        wrapping.state = wrapping.state == .on ? .off : .on
        toggleWrap(wrapping)
    }

    @objc func toggleMinimapFromMenu(_ sender: Any?) {
        guard !closing else { return }
        let next = !surface.showsMinimap
        surface.setShowsMinimap(next)
        if let settings = keyboardSettings {
            var prefs = settings.editorPreferences
            prefs.showsMinimap = next
            settings.updateEditorPreferences(prefs)
        }
        status.stringValue = next ? "Code minimap shown." : "Code minimap hidden."
    }

    @objc func chooseMonospaceFont(_ sender: NSMenuItem) {
        guard !closing, let family = sender.representedObject as? String else { return }
        surface.setCustomFontFamily(family)
        if let settings = keyboardSettings {
            var prefs = settings.editorPreferences
            prefs.customFontFamily = family
            settings.updateEditorPreferences(prefs)
        }
        status.stringValue = family.isEmpty ? "Font: System Monospace." : "Font: \(family)."
    }

    @objc func refreshGitDiffGutter(_ sender: Any?) {
        refreshGitDiffGutter(force: sender != nil)
    }

    func refreshGitDiffGutter(force: Bool = false, debounceMilliseconds: UInt64 = 0) {
        guard !closing,
              let fileURL = window?.representedURL ?? diskComparisonSource?()?.localURL,
              fileURL.isFileURL else {
            gitDiffGutterTask?.cancel()
            gitDiffGutterTask = nil
            surface.gitHeadLineChanges = [:]
            return
        }
        gitDiffGutterTask?.cancel()
        gitDiffGutterTask = Task { [weak self] in
            if debounceMilliseconds > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMilliseconds))
                guard !Task.isCancelled else { return }
            }
            guard let self, !self.closing else { return }
            let text = self.surface.textView.string
            let marks = await EditorGitDiffGutter.compute(for: fileURL, currentText: text, forceRefresh: force)
            guard !Task.isCancelled, !self.closing else { return }
            self.surface.gitHeadLineChanges = marks
        }
    }

    @objc func openQuickRunner(_ sender: Any?) {
        guard !closing else { return }
        let fileURL: URL?
        let workingDir: URL
        if let path = window?.representedURL ?? diskComparisonSource?()?.localURL, path.isFileURL {
            fileURL = path
            workingDir = path.deletingLastPathComponent()
        } else {
            fileURL = nil
            workingDir = FileManager.default.homeDirectoryForCurrentUser
        }
        let controller = EditorQuickRunnerWindowController(fileURL: fileURL, workingDirectory: workingDir, settings: keyboardSettings)
        if let parent = window, let runnerWindow = controller.window {
            ToolWindowChrome.position(runnerWindow, relativeTo: parent)
            nonisolated(unsafe) var closeToken: NSObjectProtocol?
            closeToken = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: runnerWindow, queue: .main) { [weak self, weak controller] _ in
                if let token = closeToken {
                    NotificationCenter.default.removeObserver(token)
                    closeToken = nil
                }
                Task { @MainActor [weak self, weak controller] in
                    if let self, let controller, self.quickRunnerWindow === controller {
                        self.quickRunnerWindow = nil
                    }
                }
            }
        }
        quickRunnerWindow = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        if controller.model.detectedInterpreter != nil {
            controller.model.runCurrentFile()
        }
    }

    @objc func formatStructuredDocument(_ sender: Any?) {
        guard !closing, surface.textView.isEditable else { return }
        let current = surface.textView.string
        let formatted: String
        switch selectedSyntaxLanguage {
        case .xml:
            guard let xml = try? EditorStructuredFormatters.formatXML(current) else {
                status.stringValue = "XML could not be formatted. Check for unclosed tags."
                return
            }
            formatted = xml
        case .toml:
            formatted = EditorStructuredFormatters.formatTOML(current)
        case .yaml:
            formatted = EditorStructuredFormatters.formatYAML(current)
        default:
            status.stringValue = "Built-in structured formatter supports XML, TOML, and YAML."
            return
        }
        guard formatted != current else {
            status.stringValue = "Already formatted."
            return
        }
        let full = NSRange(location: 0, length: (current as NSString).length)
        if surface.textView.shouldChangeText(in: full, replacementString: formatted) {
            surface.textView.replaceCharacters(in: full, with: formatted)
            surface.textView.didChangeText()
            status.stringValue = "Formatted \(selectedSyntaxLanguage?.title ?? "document")."
        }
    }
    @objc func findInOpenEditors(_ sender: Any?) { if !closing { openSearch.present() } }
    @objc func findCodeNameInOpenEditors(_ sender: Any?) { if !closing { openSearch.present(.codeNames) } }
    @objc func goToOpenSymbol(_ sender: Any?) { if !closing { openSearch.present(.symbols) } }
    @objc func findOpenTaskComments(_ sender: NSMenuItem) {
        if validateUserInterfaceItem(sender) { openSearch.present(.tasks) }
    }
    @objc func findOpenProblems(_ sender: NSMenuItem) {
        if validateUserInterfaceItem(sender) { openSearch.present(.problems) }
    }
    @objc func goToDocumentSymbol(_ sender: Any?) {
        guard !closing, surface.currentOutlineForSymbols?.value.entries.isEmpty == false else { return }
        openSearch.present(.documentSymbols)
    }
    @objc func findProjectFile(_ sender: Any?) {
        guard !closing else { return }
        fileSidebar?.files?.findProjectFile(in: self)
    }
    @objc func findProjectText(_ sender: Any?) {
        guard !closing else { return }
        fileSidebar?.files?.findProjectFile(in: self, purpose: .findText)
    }
    @objc func findProjectDeclarations(_ sender: Any?) {
        guard !closing else { return }
        fileSidebar?.files?.findProjectFile(in: self, purpose: .findDeclarations)
    }
    @objc func findSelectedFolderText(_ sender: Any?) {
        guard !closing, fileSidebar?.isShown == true else { return }
        fileSidebar?.files?.findProjectFile(in: self, purpose: .findFolderText)
    }
    @objc func surroundSelection(_ sender: NSMenuItem) {
        guard !closing, surface.lineCommands.canPerform, surface.textView.selectedRange().length > 0,
              let pair = EditorSurroundingPair(rawValue: sender.tag) else { return }
        surface.lineCommands.perform(.surroundSelection(pair))
    }

    var canInsertHTMLTag: Bool {
        canChangeDraftOptions && selectedSyntaxLanguage == .html && !surface.textView.hasMarkedText()
            && surface.textView.selectedRanges.count == 1
    }

    func htmlTagItems(shortcuts: Bool = false) -> [NSMenuItem] {
        let tags = EditorHTMLElement.allCases.map { tag in
            let item = BrowserMenus.item(tag.title, #selector(insertHTMLTag(_:)), target: self)
            item.representedObject = tag.rawValue
            item.toolTip = tag.opening + "…" + tag.closing
            return item
        }
        return tags + [.separator(), BrowserMenus.item("Insert HTML Link…", #selector(insertMarkupLink(_:)),
            key: shortcuts ? "k" : "", target: self)]
    }

    @objc func insertHTMLTag(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let raw = sender.representedObject as? String,
              let tag = EditorHTMLElement(rawValue: raw) else { return }
        if sender.menu === htmlTagPicker.menu, !focusEditorFromToolbar() { return }
        surface.lineCommands.perform(.insertHTMLElement(tag))
    }
    var canFormatMarkdown: Bool {
        !closing && !readOnlyPresentation && selectedSyntaxLanguage == .markdown
            && surface.textView.isEditable && !surface.textView.hasMarkedText()
            && surface.textView.selectedRanges.count == 1
    }

    var hasMarkdownFormattingSelection: Bool {
        canFormatMarkdown && surface.textView.selectedRange().length > 0
    }

    func updateMarkdownFormatting() {
        let enabled = hasMarkdownFormattingSelection
        for case let button as NSButton in markdownFormatting.arrangedSubviews where button !== markdownStylePicker {
            button.isEnabled = enabled
        }
        markdownStylePicker.isEnabled = canFormatMarkdown
    }

    func markdownBlockStyleItems() -> [NSMenuItem] {
        let styles = EditorMarkdownBlockStyle.allCases.map { style in
            let item = BrowserMenus.item(style.title, #selector(setMarkdownBlockStyle(_:)), target: self)
            item.tag = style.rawValue
            return item
        }
        func tableItem(_ action: EditorMarkdownTableAction) -> NSMenuItem {
            let item = BrowserMenus.item(action.title, #selector(editMarkdownTable(_:)), target: self)
            item.tag = action.rawValue
            return item
        }
        let alignment = NSMenuItem(title: "Align Table Column", action: nil, keyEquivalent: "")
        let choices = NSMenu(title: alignment.title)
        EditorMarkdownTableAction.allCases.filter { $0.alignment != nil }.map(tableItem).forEach(choices.addItem)
        alignment.submenu = choices
        return styles + [.separator(), BrowserMenus.item("Toggle Checklist Item", #selector(toggleMarkdownTask(_:)), target: self),
            .separator(), tableItem(.insert), tableItem(.insertRowBelow), tableItem(.convertSelection), alignment]
    }

    func markdownInlineItems(shortcuts: Bool) -> [NSMenuItem] {
        let styles = EditorMarkdownFormat.allCases.map { style in
            let item = BrowserMenus.item(style.title, #selector(formatMarkup(_:)), key: shortcuts ? style.key : "", target: self)
            item.tag = style.rawValue
            return item
        }
        return styles + [BrowserMenus.item("Insert Markdown Link…", #selector(insertMarkupLink(_:)), key: shortcuts ? "k" : "", target: self)]
    }

    func isMarkdownStyleMenu(_ sender: Any?) -> Bool {
        var parent = (sender as? NSMenuItem)?.menu
        while let menu = parent {
            if menu === markdownStylePicker.menu { return true }
            parent = menu.supermenu
        }
        return false
    }

    func isMarkupToolbarMenu(_ sender: Any?) -> Bool {
        guard let menu = (sender as? NSMenuItem)?.menu else { return false }
        return isMarkdownStyleMenu(sender) || menu === htmlTagPicker.menu
    }

    @objc func setMarkdownBlockStyle(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let style = EditorMarkdownBlockStyle(rawValue: sender.tag) else { return }
        if isMarkdownStyleMenu(sender), !focusEditorFromToolbar() { return }
        surface.lineCommands.perform(.markdownBlockStyle(style))
    }

    @objc func toggleMarkdownTask(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender) else { return }
        if isMarkdownStyleMenu(sender), !focusEditorFromToolbar() { return }
        surface.lineCommands.perform(.toggleMarkdownTask)
    }

    @objc func editMarkdownTable(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let action = EditorMarkdownTableAction(rawValue: sender.tag) else { return }
        if isMarkdownStyleMenu(sender), !focusEditorFromToolbar() { return }
        surface.lineCommands.perform(.markdownTable(action))
    }

    func focusEditorFromToolbar() -> Bool {
        guard !closing, let window, window.isKeyWindow, window.attachedSheet == nil,
              !surface.textView.hasMarkedText(), (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        return window.firstResponder === surface.textView || window.makeFirstResponder(surface.textView)
    }

    @objc func formatMarkup(_ sender: Any?) {
        if selectedSyntaxLanguage == .html, canInsertHTMLTag, surface.lineCommands.canPerform,
           let item = sender as? NSMenuItem, let style = EditorMarkdownFormat(rawValue: item.tag), !style.key.isEmpty {
            surface.lineCommands.perform(.insertHTMLElement(style == .bold ? .strong : .em))
            return
        }
        guard hasMarkdownFormattingSelection, let window, window.isKeyWindow, window.attachedSheet == nil else { return }
        let tag: Int
        if let button = sender as? NSButton, markdownFormatting.arrangedSubviews.contains(where: { $0 === button }) {
            guard focusEditorFromToolbar() else { return }
            tag = button.tag
        } else if let item = sender as? NSMenuItem {
            if isMarkdownStyleMenu(item), !focusEditorFromToolbar() { return }
            tag = item.tag
        } else { return }
        guard let style = EditorMarkdownFormat(rawValue: tag), surface.lineCommands.canPerform else { return }
        surface.lineCommands.perform(.markdownFormat(style))
    }

    var markupLinkStyle: EditorLinkMarkup? {
        if hasMarkdownFormattingSelection { return .markdown }
        if canInsertHTMLTag { return .html }
        return nil
    }

    @objc func insertMarkupLink(_ sender: Any?) {
        guard navigationChoice == nil, let style = markupLinkStyle, let parent = window else { return }
        if sender as? NSButton === markdownLinkButton || isMarkupToolbarMenu(sender) {
            guard focusEditorFromToolbar() else { return }
        }
        guard surface.lineCommands.canPerform else { return }
        let generation = surface.generation, selection = surface.textView.selectedRange()
        let sheet = NativeTextInputSheet(title: "Insert \(style.rawValue) Link", confirmTitle: "Insert Link",
            message: "Enter a web address, an email link or a relative path.", initial: "",
            fieldLabel: "Link destination", hint: "Use %20 for spaces in a path.") { value in
            EditorLinkMarkup.target(value) == nil ? "Use a web address, a mailto link or a relative path without spaces." : nil
        }
        navigationChoice = Task { [weak self, weak parent] in
            guard let parent else { self?.navigationChoice = nil; return }
            let destination = await sheet.choose(in: parent)
            guard let self else { return }
            navigationChoice = nil
            guard let destination, !Task.isCancelled, !closing, window === parent, parent.attachedSheet == nil,
                  surface.generation == generation, surface.textView.selectedRange() == selection,
                  parent.isKeyWindow || NSApp.keyWindow == nil else { return }
            if !parent.isKeyWindow { parent.makeKeyAndOrderFront(nil) }
            guard focusEditorFromToolbar(), markupLinkStyle == style else { return }
            surface.lineCommands.perform(style == .markdown ? .markdownLink(destination) : .htmlLink(destination))
        }
    }
    @objc func adjustEditorSelection(_ sender: NSMenuItem) {
        guard !closing, let direction = EditorSelectionAdjustment(rawValue: sender.tag) else { return }
        surface.lineCommands.adjustSelection(direction)
    }
    @objc func changeCodeFold(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let command = CodeFoldingCommand(rawValue: sender.tag) else { return }
        switch command {
        case .fold: surface.setSelectedBlock(folded: true)
        case .unfold: surface.setSelectedBlock(folded: false)
        case .unfoldAll: surface.revealAllCodeBlocks()
        case .foldTopLevel:
            let remaining = surface.foldTopLevelBlocks()
            if remaining > 0 {
                reportNavigation("Some blocks stay expanded because the document reached its folding limit.")
            }
        }
    }
    @objc func toggleVisibleScopeFold(_ sender: Any?) {
        guard !closing, let window, window.isKeyWindow, window.attachedSheet == nil,
              surface.toggleVisibleScopeFold() else { return }
        window.makeFirstResponder(surface.textView)
    }
    @objc func performLineCommand(_ sender: NSMenuItem) {
        guard !closing, surface.lineCommands.canPerform else { return }
        let command: EditorLineCommand
        switch sender.tag {
        case 0: command = .duplicateSelectedLines
        case 22: command = .duplicateSelectedLinesUp
        case 20: command = .insertLineBelow
        case 21: command = .insertLineAbove
        case 1: command = .moveLinesUp
        case 2: command = .moveLinesDown
        case 3:
            guard let style = lineCommentStyle else { return }
            command = .toggleLineComment(style)
        case 5 where selectedSyntaxLanguage == .jsonLines:
            command = .compactJSONRecords
        case 4, 5, 9, 11:
            guard supportsJSONFormatting else { return }
            let style: EditorJSONFormat = switch sender.tag {
            case 5: .compact
            case 9: .asWritten(surface.indentationPreferences)
            case 11: .enclosingBlock(surface.indentationPreferences)
            default: .indented(surface.indentationPreferences)
            }
            command = .formatJSON(style,
                                  allowsComments: selectedSyntaxLanguage == .jsonc)
        case 6, 7: command = .sortSelectedLines(descending: sender.tag == 7)
        case 8: command = .trimTrailingWhitespace
        case 16:
            guard surface.textView.selectedRange().length > 0 else { return }
            command = .removeDuplicateLines
        case 17: command = .deleteSelectedLines
        case 18: command = .joinSelectedLines
        case 19:
            guard surface.textView.selectedRange().length > 0 else { return }
            command = .reverseSelectedLines
        case 10, 14:
            guard validateUserInterfaceItem(sender), let repair = surface.issues.first?.jsonRepair else { return }
            let allowsComments = selectedSyntaxLanguage == .jsonc
            command = sender.tag == 10 ? .repairJSONPunctuation(repair, allowsComments: allowsComments)
                : .formatJSON(.repairAndIndent(surface.indentationPreferences, repair), allowsComments: allowsComments)
        case 12, 13:
            guard supportsJSONFormatting else { return }
            command = .moveJSONItem(sender.tag == 12 ? .earlier : .later, allowsComments: selectedSyntaxLanguage == .jsonc)
        case 15:
            guard supportsJSONFormatting else { return }
            command = .sortJSONObjectProperties(allowsComments: selectedSyntaxLanguage == .jsonc)
        default: return
        }
        surface.lineCommands.perform(command)
    }
    @objc func transformSelectedCase(_ sender: NSMenuItem) {
        guard !closing, !readOnlyPresentation, surface.lineCommands.canPerform,
              surface.textView.selectedRange().length > 0,
              let raw = sender.representedObject as? String,
              let style = TextCaseStyle(rawValue: raw) else { return }
        surface.lineCommands.perform(.transformCase(style))
    }
    var selectedSyntaxLanguage: TextSyntaxLanguage? {
        let languages = TextSyntaxLanguage.allCases
        guard languages.indices.contains(language.indexOfSelectedItem) else { return nil }
        return languages[language.indexOfSelectedItem]
    }
    var lineCommentStyle: EditorLineCommentStyle? { selectedSyntaxLanguage?.lineCommentStyle }
    var supportsJSONFormatting: Bool {
        selectedSyntaxLanguage == .json || selectedSyntaxLanguage == .jsonc
    }
    var showsJSONMenu: Bool {
        supportsJSONPointerNavigation || selectedSyntaxLanguage == .jsonLines
    }

    enum OutlineSyntaxCheck: Int, CaseIterable {
        case toml = 8
        case appleStrings = 9
        case yaml = 10
        case yamlKeys = 11

        var presentation: (language: TextSyntaxLanguage, title: String, id: String, complete: String, partial: String) {
            switch self {
            case .toml:
                (.toml, "Check TOML Structure", "editor-check-toml", "No issues found in the checked TOML keys, tables or delimiters.",
                 "Traverse could only check part of the TOML structure.")
            case .appleStrings:
                (.appleStrings, "Check Strings Structure", "editor-check-strings", "The quoted Strings entries are complete.",
                 "Traverse could only check part of the Strings table.")
            case .yaml:
                (.yaml, "Check YAML References", "editor-check-yaml", "No unresolved YAML aliases found.",
                 "Traverse could only check part of the YAML references.")
            case .yamlKeys:
                (.yaml, "Check Repeated YAML Block Keys", "editor-check-yaml-keys", "No repeated YAML block keys found.",
                 "Traverse could only check part of the YAML draft.")
            }
        }
    }

    static let json5CheckTag = 26

    var toolbarSyntaxCheck: (tag: Int, title: String, id: String)? {
        if let check = OutlineSyntaxCheck.allCases.first(where: { $0.presentation.language == selectedSyntaxLanguage }) {
            return (check.rawValue, check.presentation.title, check.presentation.id)
        }
        if let check = selectedToolchainSyntaxCheck {
            return (check.rawValue, check.title, check.identifier)
        }
        return switch selectedSyntaxLanguage {
        case .json, .jsonc: (0, "Check JSON", "editor-check-json")
        case .json5: (Self.json5CheckTag, "Check JSON5 Syntax", "editor-check-json5")
        case .jsonLines: (0, "Check JSON Lines", "editor-check-json")
        case .xml:
            EditorXMLCheck.isPropertyListName(openSearchName) ? (5, "Check Property List", "editor-check-xml")
                : (4, "Check XML Syntax", "editor-check-xml")
        case .csv: (7, "Check CSV", "editor-check-table")
        case .tsv: (7, "Check TSV", "editor-check-table")
        default: nil
        }
    }

    func updateDocumentTools() {
        let check = toolbarSyntaxCheck
        documentTools.isHidden = check == nil
        let formatter: EditorToolchainSyntaxCheck? = selectedToolchainSyntaxCheck.flatMap { $0.formatter == nil ? nil : $0 }
        formatDocumentButton.isHidden = !(supportsJSONFormatting || formatter != nil) || readOnlyPresentation
        formatDocumentButton.isEnabled = !closing && surface.textView.isEditable
        formatDocumentButton.setAccessibilityIdentifier(formatter?.formatIdentifier ?? "editor-format-json")
        formatDocumentButton.setAccessibilityLabel(formatter?.formatTitle ?? "Format JSON")
        formatDocumentButton.toolTip = formatter?.formatTitle ?? "Format the JSON draft"
        sortRowsButton.isHidden = documentPreviewFormat?.delimiter == nil || readOnlyPresentation
        sortRowsButton.isEnabled = !closing && !documentWorking && surface.textView.isEditable
        if let check {
            checkDocumentButton.setAccessibilityIdentifier(check.id)
            checkDocumentButton.setAccessibilityLabel(check.title)
            checkDocumentButton.toolTip = check.title
        }
        if let item = ownMenu?.item(withTitle: "Edit")?.submenu?.items.first(where: {
            $0.action == #selector(checkDocumentSyntax(_:)) && EditorToolchainSyntaxCheck(rawValue: $0.tag) != nil
        }) { updateToolchainMenu(item) }
        ownMenu?.item(withTitle: "Edit")?.submenu?.items.first(where: {
            $0.action == #selector(checkDocumentSyntax(_:)) && $0.tag == Self.json5CheckTag
        })?.isHidden = selectedSyntaxLanguage != .json5
        for item in ownMenu?.item(withTitle: "Edit")?.submenu?.items ?? []
            where item.action == #selector(formatToolchainDraft(_:)) || item.action == #selector(formatToolchainSelection(_:)) {
            updateToolchainFormatMenu(item)
        }
        ownMenu?.item(withTitle: "Edit")?.submenu?.items.first(where: {
            $0.action == #selector(checkWithClangStandard(_:))
        })?.isHidden = !offersClangStandard
        ownMenu?.item(withTitle: "Edit")?.submenu?.items.first(where: {
            $0.action == #selector(checkWithPythonGrammar(_:))
        })?.isHidden = selectedToolchainSyntaxCheck != .python
        ownMenu?.item(withTitle: "Edit")?.submenu?.items.first(where: {
            $0.action == #selector(checkWithSwiftLanguageMode(_:))
        })?.isHidden = selectedToolchainSyntaxCheck != .swift
        ownMenu?.item(withTitle: "Edit")?.submenu?.items.first(where: {
            $0.action == #selector(checkAsJavaScriptModule(_:))
        })?.isHidden = selectedToolchainSyntaxCheck != .javaScript || !supportsJavaScriptModuleCheck
    }

    func updateToolchainMenu(_ item: NSMenuItem) {
        let check = selectedToolchainSyntaxCheck
        item.isHidden = check == nil
        if let check { item.title = check.title; item.tag = check.rawValue }
    }

    func updateToolchainFormatMenu(_ item: NSMenuItem) {
        let check = selectedToolchainSyntaxCheck
        item.isHidden = check?.formatter == nil || readOnlyPresentation
        if let check { item.title = item.action == #selector(formatToolchainSelection(_:)) ? check.formatSelectionTitle : check.formatTitle }
    }

    @objc func formatDocumentFromToolbar(_ sender: NSButton) {
        let hasFormatter = selectedToolchainSyntaxCheck?.formatter != nil
        guard sender === formatDocumentButton, (supportsJSONFormatting || hasFormatter), !readOnlyPresentation,
              focusEditorFromToolbar() else { return }
        if hasFormatter { formatToolchainDraft(nil); return }
        let style = EditorJSONFormat.indented(surface.indentationPreferences)
        surface.lineCommands.perform(.formatJSON(style, allowsComments: selectedSyntaxLanguage == .jsonc))
    }

    @objc func checkDocumentFromToolbar(_ sender: NSButton) {
        guard sender === checkDocumentButton, let check = toolbarSyntaxCheck, focusEditorFromToolbar() else { return }
        performSyntaxCheck(tag: check.tag)
    }

    @objc func goToDelimitedCell(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window, let delimiter = documentPreviewFormat?.delimiter else { return }
        let generation = surface.generation
        let origin = surface.textView.selectedRange()
        let text = surface.textView.string
        let sheet = NativeTextInputSheet(title: "Go to Cell", confirmTitle: "Go to Cell",
            message: "Enter a cell address in column-and-row order, such as B3.", initial: "", fieldLabel: "Cell address",
            hint: "The first row is row 1, including a header when present.") {
            EditorDelimitedPreview.CellAddress($0) == nil ? "Enter a column letter and a positive row number." : nil
        }
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let parent, let input = await sheet.choose(in: parent),
                  let address = EditorDelimitedPreview.CellAddress(input), !Task.isCancelled else { return }
            let result = await EditorBackgroundWork.run {
                EditorDelimitedPreview.locateCell(address, in: text, delimiter: delimiter, cancelled: { Task.isCancelled })
            }
            guard let self, let result, !Task.isCancelled, !closing, parent === window, parent.isVisible,
                  parent.isKeyWindow, parent.attachedSheet == nil, parent.firstResponder === surface.textView,
                  surface.generation == generation, documentPreviewFormat?.delimiter == delimiter,
                  surface.textView.selectedRanges.count == 1, surface.textView.selectedRange() == origin,
                  !surface.textView.hasMarkedText() else { return }
            switch result {
            case .found(let range):
                if surface.goToTextRange(range, generation: generation) { reportNavigation("Selected cell \(address.name).") }
            case .unavailable(let message): reportNavigation(message)
            }
        }
    }

    @objc func copyDelimitedCellAddress(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window, let delimiter = documentPreviewFormat?.delimiter else { return }
        let generation = surface.generation, selection = surface.textView.selectedRange(), text = surface.textView.string
        let clipboard = navigationPasteboard, revision = clipboard.changeCount
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let result = await EditorBackgroundWork.run {
            EditorDelimitedPreview.addressOfCell(containing: selection, in: text, delimiter: delimiter, cancelled: { Task.isCancelled })
        }
            guard let self, let parent, let result, !Task.isCancelled, !closing, parent === window, parent.isKeyWindow,
                  parent.attachedSheet == nil, parent.firstResponder === surface.textView, surface.generation == generation,
                  documentPreviewFormat?.delimiter == delimiter, surface.textView.selectedRanges.count == 1,
                  surface.textView.selectedRange() == selection, !surface.textView.hasMarkedText() else { return }
            switch result {
            case .found(let address): copyNavigationReference(address.name, to: clipboard, expectedRevision: revision,
                kind: "cell address", success: "Copied cell \(address.name).")
            case .unavailable(let message): reportNavigation(message)
            }
        }
    }

    @objc func findMatchingDelimitedCells(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window,
              let delimiter = documentPreviewFormat?.delimiter else { return }
        let selection = surface.textView.selectedRange()
        reviewDraftChoice(in: parent, prepare: { text in
            guard let result = EditorDelimitedPreview.matchingCells(containing: selection, in: text,
                delimiter: delimiter, cancelled: { Task.isCancelled }) else { throw CancellationError() }
            return result
        }, makeChoice: { editor, result -> NativeChoiceSheet<NSRange>? in
            switch result {
            case .unavailable(let message):
                editor.reportNavigation(message)
            case .matches(let matches, let limited):
                guard matches.count > 1 else {
                    editor.reportNavigation("No other cell in this column has the same value.")
                    return nil
                }
                guard let lines = editor.surface.lineIndex else { return nil }
                let rows = matches.map { match -> NativeChoiceSheet<NSRange>.Row in
                    let line = lines.location(at: match.range.location)?.line ?? 1
                    let detail = "Line \(line.formatted())" + (match.isSelected ? " · Current cell" : "")
                    return .init(title: match.address.name, detail: detail, value: match.range)
                }
                let next = matches.firstIndex(where: \.isSelected).map { ($0 + 1) % rows.count } ?? 0
                return .init(title: "Matching Cells", heading: "Matching Cells in This Column", confirm: "Go to Cell",
                    rows: rows, initialSelection: next,
                    note: limited ? "Showing the first \(rows.count.formatted()) matching cells." : nil,
                    filterPrompt: rows.count > 8 ? "Filter by cell address or line" : nil)
            }
            return nil
        }, accept: { editor, range, generation in
            editor.surface.goToTextRange(range, generation: generation)
        })
    }

    struct TableSortChoice: Sendable {
        let column: Int
        var ascending = true
        var keepsFirstRow = true
    }

    struct TableDraft: Sendable {
        let text: String
        let generation: UUID
        let selection: NSRange
        let format: TextDocumentFormat
        let delimiter: EditorDelimitedPreview.Delimiter
    }

    var canEditDelimitedTable: Bool {
        canChangeDraftOptions && documentPreviewFormat?.delimiter != nil && surface.textView.selectedRanges.count == 1
    }

    func captureTableDraft() -> (TableDraft, NSWindow)? {
        guard canEditDelimitedTable, focusEditorFromToolbar(), let parent = window,
              let delimiter = documentPreviewFormat?.delimiter else { return nil }
        return (.init(text: surface.textView.string, generation: surface.generation, selection: surface.textView.selectedRange(),
                      format: surface.documentFormat, delimiter: delimiter), parent)
    }

    func tableDraftIsCurrent(_ draft: TableDraft, in parent: NSWindow) -> Bool {
        let editing = surface.textView
        return !Task.isCancelled && !closing && !readOnlyPresentation && !documentWorking && window === parent && parent.isVisible
            && parent.attachedSheet == nil && editing.isEditable && !editing.hasMarkedText()
            && surface.generation == draft.generation && surface.documentFormat == draft.format && documentPreviewFormat?.delimiter == draft.delimiter
            && editing.selectedRanges.count == 1 && editing.selectedRange() == draft.selection
            && editing.string.utf16.elementsEqual(draft.text.utf16)
    }

    @objc func sortDelimitedRows(_ sender: Any?) {
        guard let (draft, parent) = captureTableDraft() else { return }
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let prepared = await EditorBackgroundWork.run {
            EditorDelimitedPreview.prepareSort(draft.text, delimiter: draft.delimiter, cancelled: { Task.isCancelled })
        }
            guard let self, let parent, let prepared else { return }
            guard parent.isKeyWindow, tableDraftIsCurrent(draft, in: parent) else { return }
            let table: EditorDelimitedPreview.PreparedTable
            switch prepared {
            case .available(let value): table = value
            case .unavailable(let message):
                reportNavigation(message)
                return
            }
            let rows = table.firstRowValues.enumerated().map { index, value in
                NativeChoiceSheet<TableSortChoice>.Row(title: "Column \(index + 1)", detail: value, value: .init(column: index))
            }
            let sheet = NativeChoiceSheet(title: "Sort Rows", heading: "Sort by Column", rows: rows,
                primary: .init(title: "Sort Ascending", identifier: "editor-sort-ascending") { choice, keep in
                    .init(column: choice.column, ascending: true, keepsFirstRow: keep)
                },
                alternate: .init(title: "Sort Descending", identifier: "editor-sort-descending") { choice, keep in
                    .init(column: choice.column, ascending: false, keepsFirstRow: keep)
                },
                option: .init(title: "Keep first row in place", help: "Keep the column headings above the sorted rows.", initial: true),
                size: .init(width: 490, height: 350), fitsShortList: rows.count <= 4)
            guard let choice = await sheet.choose(in: parent), tableDraftIsCurrent(draft, in: parent),
                  parent.isKeyWindow || NSApp.keyWindow == nil || sheet.isReturningKeyFocus else { return }
            if !parent.isKeyWindow { parent.makeKeyAndOrderFront(nil) }
            let outcome = await EditorBackgroundWork.run { () -> (EditorDelimitedPreview.TableEdit, TextDocumentValue?)? in
                guard let result = table.sort(column: choice.column, ascending: choice.ascending,
                                              keepsFirstRow: choice.keepsFirstRow, selection: draft.selection,
                                              cancelled: { Task.isCancelled }) else { return nil }
                if case .replacement(let edit) = result {
                    return (result, try? TextDocumentValue.edited(edit.text, format: draft.format))
                }
                return (result, nil)
            }
            guard let (result, value) = outcome, tableDraftIsCurrent(draft, in: parent), parent.isKeyWindow,
                  parent.makeFirstResponder(surface.textView) else { return }
            switch result {
            case .unchanged: reportNavigation("Column \(choice.column + 1) is already in order.")
            case .unavailable(let message): reportNavigation(message)
            case .replacement(let edit):
                if let value, surface.applyTextReplacement(edit, expecting: value, action: "Sort Rows") {
                    reportNavigation("Sorted rows by column \(choice.column + 1).")
                } else {
                    reportNavigation("Traverse couldn’t sort this draft in its current format.")
                }
            }
        }
    }

    var notebookCellSelection: NSRange? {
        documentPreviewFormat == .notebook ? navigationSourceSelection(in: []) : nil
    }

    @objc func copyNotebookCellSource(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window, let selection = notebookCellSelection else { return }
        let generation = surface.generation, text = surface.textView.string
        let clipboard = navigationPasteboard, revision = clipboard.changeCount
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let result = await EditorBackgroundWork.run {
                EditorNotebookPreview.cellSource(in: text, selection: selection, cancelled: { Task.isCancelled })
            }
            guard let self, let parent, let result, !Task.isCancelled, !closing, window === parent,
                  surface.generation == generation, notebookCellSelection == selection else { return }
            switch result {
            case .found(let index, let source):
                copyNavigationReference(source, to: clipboard, expectedRevision: revision,
                    kind: "notebook cell source", success: "Copied the source of cell \(index).")
            case .noSelectedCell: reportNavigation("Put the cursor inside one notebook cell to copy its source.")
            case .emptyCell: reportNavigation("This notebook cell has no source text.")
            case .unavailable(let message): reportNavigation(message)
            }
        }
    }

    @objc func moveDelimitedColumn(_ sender: Any?) {
        guard let (draft, parent) = captureTableDraft() else { return }
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let prepared = await EditorBackgroundWork.run {
            EditorDelimitedPreview.prepareColumnMove(draft.text, delimiter: draft.delimiter, selection: draft.selection,
                cancelled: { Task.isCancelled })
        }
            guard let self, let parent, let prepared, parent.isKeyWindow, tableDraftIsCurrent(draft, in: parent) else { return }
            let move: EditorDelimitedPreview.SelectedColumn
            switch prepared {
            case .available(let value): move = value
            case .unavailable(let message):
                reportNavigation(message)
                return
            }
            let origin = move.address.column
            let choices = move.headingValues.enumerated().compactMap { index, header -> NativeChoiceSheet<Int>.Row? in
                guard index != origin else { return nil }
                let side = index < origin ? "Before" : "After"
                return .init(title: "Position \(index + 1)", detail: "\(side) \(header)", value: index)
            }
            let prompt = NativeChoiceSheet(title: "Move Column", heading: "Move Column \(origin + 1)", confirm: "Move Column",
                rows: choices, note: "Reorder the column in all \(move.rowCount.formatted()) rows.")
            guard let destination = await prompt.choose(in: parent), tableDraftIsCurrent(draft, in: parent),
                  parent.isKeyWindow || NSApp.keyWindow == nil || prompt.isReturningKeyFocus else { return }
            if !parent.isKeyWindow { parent.makeKeyAndOrderFront(nil) }
            let result = await EditorBackgroundWork.run { () -> (EditorDelimitedPreview.TableEdit, TextDocumentValue?)? in
                guard let edit = move.move(to: destination, cancelled: { Task.isCancelled }) else { return nil }
                if case .replacement(let replacement) = edit {
                    return (edit, try? TextDocumentValue.edited(replacement.text, format: draft.format))
                }
                return (edit, nil)
            }
            guard let (edit, value) = result, tableDraftIsCurrent(draft, in: parent), parent.isKeyWindow,
                  parent.makeFirstResponder(surface.textView) else { return }
            switch edit {
            case .unchanged: reportNavigation("These columns already contain the same values.")
            case .unavailable(let message): reportNavigation(message)
            case .replacement(let replacement):
                if let value, surface.applyTextReplacement(replacement, expecting: value, action: "Move Column") {
                    reportNavigation("Moved the column to position \(destination + 1).")
                } else {
                    reportNavigation("Traverse couldn’t move this column in the current draft.")
                }
            }
        }
    }

    @objc func editDelimitedRow(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let command = EditorDelimitedPreview.RowCommand(rawValue: sender.tag) else { return }
        editDelimitedTable(title: command.title, completion: command.completion) { draft in
            EditorDelimitedPreview.editRow(command, in: draft.text, delimiter: draft.delimiter, selection: draft.selection,
                cancelled: { Task.isCancelled })
        }
    }

    @objc func editDelimitedColumn(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let command = EditorDelimitedPreview.ColumnCommand(rawValue: sender.tag) else { return }
        editDelimitedTable(title: command.title, completion: command.completion) { draft in
            EditorDelimitedPreview.editColumn(command, in: draft.text, delimiter: draft.delimiter, selection: draft.selection,
                cancelled: { Task.isCancelled })
        }
    }

    @objc func renameDelimitedHeading(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let (draft, parent) = captureTableDraft() else { return }
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let result = await EditorBackgroundWork.run {
            EditorDelimitedPreview.prepareColumnHeading(draft.text, delimiter: draft.delimiter, selection: draft.selection,
                cancelled: { Task.isCancelled })
        }
            guard let self, let parent, let result, tableDraftIsCurrent(draft, in: parent), parent.isKeyWindow,
                  parent.firstResponder === surface.textView else { return }
            let column: EditorDelimitedPreview.SelectedColumn
            switch result {
            case .available(let selected): column = selected
            case .unavailable(let message):
                reportNavigation(message)
                return
            }
            let title = "Rename Column Header"
            let original = column.heading
            let initial = original.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) ? "" : original
            let prompt = NativeTextInputSheet(title: title, confirmTitle: "Rename",
                message: "Change the first row’s header for column \(column.address.column + 1).",
                initial: initial, fieldLabel: "Column header") {
                    column.acceptsHeading($0) ? nil : "Enter a different name on one line, up to 2 KiB."
                }
            guard let name = await prompt.choose(in: parent), tableDraftIsCurrent(draft, in: parent),
                  parent.isKeyWindow || NSApp.keyWindow == nil else { return }
            if !parent.isKeyWindow { parent.makeKeyAndOrderFront(nil) }
            guard parent.makeFirstResponder(surface.textView) else { return }
            await applyDelimitedTableEdit(draft, in: parent, title: title, completion: "Renamed the column header.") { _ in
                column.renameHeading(to: name, cancelled: { Task.isCancelled })
            }
        }
    }

    func editDelimitedTable(title: String, completion: String,
                                    transform: @escaping @Sendable (TableDraft) -> EditorDelimitedPreview.TableEdit?) {
        guard let (draft, parent) = captureTableDraft() else { return }
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let self, let parent else { return }
            await applyDelimitedTableEdit(draft, in: parent, title: title, completion: completion, transform: transform)
        }
    }

    func applyDelimitedTableEdit(_ draft: TableDraft, in parent: NSWindow, title: String, completion: String,
        transform: @escaping @Sendable (TableDraft) -> EditorDelimitedPreview.TableEdit?) async {
        let result = await EditorBackgroundWork.run { () -> (EditorDelimitedPreview.TableEdit, TextDocumentValue?)? in
            guard let edit = transform(draft) else { return nil }
            if case .replacement(let replacement) = edit {
                let updated = (draft.text as NSString).replacingCharacters(in: replacement.range, with: replacement.text)
                return (edit, try? TextDocumentValue.edited(updated, format: draft.format))
            }
            return (edit, nil)
        }
        guard let (edit, value) = result, tableDraftIsCurrent(draft, in: parent),
              parent.isKeyWindow, parent.firstResponder === surface.textView else { return }
        switch edit {
        case .replacement(let replacement):
            if let value, surface.applyTextReplacement(replacement, expecting: value, action: title) {
                reportNavigation(completion)
            } else { reportNavigation("Traverse couldn’t apply this table edit to the current draft.") }
        case .unavailable(let message): reportNavigation(message)
        case .unchanged: break
        }
    }

    var canChangeDraftOptions: Bool {
        !closing && !readOnlyPresentation && !documentWorking && surface.textView.isEditable
            && window?.isKeyWindow == true && window?.attachedSheet == nil && navigationChoice == nil
            && (window?.firstResponder as? NSTextView)?.hasMarkedText() != true
    }

    func indentationCommands() -> [NSMenuItem] {
        let choices = EditorIndentationChoice.allCases.map { choice in
            let item = BrowserMenus.item(choice.title, #selector(chooseIndentation(_:)), target: self)
            item.tag = choice.rawValue
            return item
        }
        let conversions = EditorIndentationConversion.allCases.map { conversion in
            let item = BrowserMenus.item(conversion.title, #selector(convertIndentation(_:)), target: self)
            item.tag = conversion.rawValue
            let target = surface.textView.selectedRange().length == 0 ? "the draft" : "the selected lines"
            item.toolTip = "Convert the leading whitespace of \(target) at the current tab width."
            return item
        }
        let project = BrowserMenus.item("Use Project Indentation…", #selector(chooseProjectIndentation(_:)), target: self)
        project.isHidden = diskComparisonSource == nil
        let whitespace = BrowserMenus.item("Apply Project Whitespace…", #selector(applyProjectWhitespace(_:)), target: self)
        whitespace.isHidden = project.isHidden
        return choices + [project, whitespace, .separator()] + conversions
    }

    func updateIndentationButton() {
        let indentation = surface.indentationPreferences
        let differentTabWidth = indentation.columns != indentation.tabStopColumns
        let title = if indentation.insertion == .spaces { "\(indentation.columns) spaces" }
            else if differentTabWidth { "Indent \(indentation.columns)" } else { "Tabs" }
        if indentationButton.title != title { indentationButton.title = title }
        let source = surface.usesProjectIndentation ? "Project EditorConfig"
            : surface.usesDetectedIndentation ? "Matched from this file"
            : surface.indentationChoice == .settings ? "Editor Settings" : "This editor only"
        let tabDisplay = differentTabWidth ? " · Tabs display at \(indentation.tabStopColumns) columns" : ""
        indentationButton.toolTip = title + tabDisplay + " · " + source
        indentationButton.setAccessibilityValue(indentationButton.toolTip)
    }

    @objc func showIndentationMenu(_ sender: NSButton) {
        guard canChangeDraftOptions else { return }
        let menu = NSMenu(title: "Indentation")
        indentationCommands().forEach(menu.addItem)
        menu.popUp(positioning: nil, at: .init(x: 0, y: sender.bounds.maxY), in: sender)
    }

    @objc func chooseIndentation(_ item: NSMenuItem) {
        guard validateUserInterfaceItem(item), let choice = EditorIndentationChoice(rawValue: item.tag),
              window?.makeFirstResponder(surface.textView) == true else { return }
        surface.chooseIndentation(choice)
    }

    @objc func chooseProjectIndentation(_ item: NSMenuItem) {
        chooseProjectConfiguration(item, change: .indentation)
    }

    @objc func applyProjectWhitespace(_ item: NSMenuItem) {
        chooseProjectConfiguration(item, change: .whitespace)
    }

    enum ProjectConfigurationChange: Sendable { case indentation, whitespace }
    enum ProjectConfigurationPlan: Sendable {
        case indentation(LocalEditorConfigIndentation)
        case whitespace(EditorProjectWhitespaceEdit, TextDocumentValue)
        case unchanged
    }

    func chooseProjectConfiguration(_ item: NSMenuItem, change: ProjectConfigurationChange) {
        guard validateUserInterfaceItem(item), let window, let source = diskComparisonSource?(), let local = source.localURL else { return }
        #if DEBUG
        if let folder = projectIndentationFolderForVerification {
            readProjectConfiguration(for: source, change: change, in: window) { folder }
            return
        }
        #endif
        let start = fileSidebar?.files?.projectFolder ?? local.deletingLastPathComponent()
        readProjectConfiguration(for: source, change: change, in: window) {
            let panel = NSOpenPanel()
            panel.title = "Choose a Project Folder"
            panel.message = "Traverse will look for .editorconfig along this file’s folder path inside the selected project."
            panel.prompt = "Use Folder"
            panel.directoryURL = start
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.resolvesAliases = false
            panel.canDownloadUbiquitousContents = false
            panel.canResolveUbiquitousConflicts = false
            let response = await withTaskCancellationHandler {
                await panel.beginSheetModal(for: window)
            } onCancel: { Task { @MainActor in panel.cancel(nil) } }
            return response == .OK ? panel.url : nil
        }
    }

}
