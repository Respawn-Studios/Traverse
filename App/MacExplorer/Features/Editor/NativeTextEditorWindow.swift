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

/// Standard nil-target actions must continue following the focused responder,
/// which may be a document or a Find field rather than this window controller.
@objc private protocol NativeTextUndoActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
}

struct EditorTextCopyResult { let id: UUID; let title: String }
struct EditorFileComparisonSource {
    enum Reference: Equatable {
        case local(URL)
        case googleDrive(folder: UUID, item: String)
        case connectedOriginal(UUID)
    }

    let reference: Reference
    let name: String
    let draftBinding: TextDocumentBinding?
    let capture: @MainActor () async throws -> EditorComparisonCapture

    var localURL: URL? {
        guard case .local(let url) = reference else { return nil }
        return url
    }
}

/// Native presentation only. The document owner supplies semantic commands and
/// installs the app's shared tool chrome; this class has no file I/O authority.
@MainActor
final class NativeTextEditorWindow: NSWindowController, NSWindowDelegate, NSPopoverDelegate, NSMenuDelegate, NSUserInterfaceValidations {
    enum CodeFoldingCommand: Int {
        case fold, unfold, unfoldAll, foldTopLevel
    }

    enum SaveAnnouncement {
        case saved(newerEditsRemain: Bool), notSaved, conflict, historyNeedsReview, needsReview, stopped

        var message: String {
            switch self {
            case .saved(false): String(localized: "Saved.")
            case .saved(true): String(localized: "Captured text saved. Newer edits remain unsaved.")
            case .notSaved: String(localized: "Not saved. Your text remains in the editor.")
            case .conflict: String(localized: "Not saved. The file changed. Reload or save a copy.")
            case .historyNeedsReview: String(localized: "Not saved. Review saved versions. Your text remains in the editor.")
            case .needsReview: String(localized: "Save needs review. Keep this text and review the result.")
            case .stopped: String(localized: "Save stopped. Your text remains in the editor.")
            }
        }
    }
    let surface = NativeTextEditorSurface(frame: .zero)
    let saveButton = NSButton(title: "Save", target: nil, action: nil)
    let saveAsButton = NSButton(title: "Save As…", target: nil, action: nil)
    let cloudDraftButton = NSButton(title: "Publish to Drive…", target: nil, action: nil)
    let reloadButton = NSButton(title: "Reload", target: nil, action: nil)
    let recoveryButton = NSButton(title: "Review Versions…", target: nil, action: nil)
    let beforeSaveButton = NSButton(title: "Before Save", target: nil, action: nil)
    let editedSaveButton = NSButton(title: "Edited Text", target: nil, action: nil)
    var onRefusedVersion: ((RemoteRetainedTextChoice.Version) -> Void)?
    let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    let textCopyButton = NSButton(title: "Save a Text Copy…", target: nil, action: nil)
    let textCopyResultsButton = NSButton(title: "Copy Results…", target: nil, action: nil)
    let wrapping = NSButton(checkboxWithTitle: "Wrap lines", target: nil, action: nil)
    let language = NSPopUpButton()
    let status = NSTextField(labelWithString: "Ready")
    let position = BrowserKeyboardButton(frame: .zero)
    let format = BrowserKeyboardButton(frame: .zero)
    let indentationButton = BrowserKeyboardButton(frame: .zero)
    let issuesButton = NSButton()
    let schemaButton = NSButton(title: "Schema", target: nil, action: nil)
    let repairIssueButton = NSButton(title: "Fix", target: nil, action: nil)
    let diagnosticActions = NSStackView()
    let documentTools = NSStackView()
    let formatDocumentButton = NSButton(title: "Format", target: nil, action: nil)
    let checkDocumentButton = NSButton(title: "Check", target: nil, action: nil)
    let sortRowsButton = NSButton(title: "Sort…", target: nil, action: nil)
    let markdownFormatting = NSStackView()
    let markdownStylePicker = NSPopUpButton(frame: .zero, pullsDown: true)
    let markdownLinkButton = NSButton(frame: .zero)
    let htmlTagPicker = NSPopUpButton(frame: .zero, pullsDown: true)
    let documentPreviewButton = NSButton(frame: .zero)
    var documentViewport: EditorDocumentViewport?
    var previewFollowsSource = false
    let banner = NSTextField(wrappingLabelWithString: "")
    let bannerRow = NSStackView()
    let diskCompareButton = NSButton(title: "Compare with Disk", target: nil, action: nil)
    let locationRow = NSStackView()
    let locationIcon = NSImageView()
    let locationLabel = NSTextField(labelWithString: "")
    let scrollContextButton = NSButton()
    let scrollFoldButton = NSButton()
    let recoveryActions = NSStackView()
    let refusedActions = NSStackView()
    let copyActions = NSStackView()
    let commandBar = NSStackView()
    var closing = false
    var acceptedCloseEditable: Bool?
    var hasPresentedEditor = false
    let openSearchID = UUID()
    var openSearchPresented = false
    var openSearchName: String
    var openSearchContext = ""
    var isWorkflowFile = false
    var openSearchStorage: EditorOpenSearch?
    var openSearch: EditorOpenSearch {
        if let openSearchStorage { return openSearchStorage }
        let search = EditorOpenSearch(owner: self); openSearchStorage = search
        return search
    }
    var retainPresentationDuringClose = false
    var ownMenu: NSMenu?
    var keyboardObservation: AnyCancellable?
    var textSizeObservation: AnyCancellable?
    weak var keyboardSettings: BrowserSettings?
    var usesControlAliases = false
    let lineNavigation = EditorLineNavigation()
    var navigationChoice: Task<Void, Never>?
    #if DEBUG
    var projectIndentationFolderForVerification: URL?
    #endif
    var jsonSchemaSnapshot: EditorJSONSchemaSnapshot? {
        get { surface.selectedJSONSchema }
        set {
            if newValue?.id != jsonSchemaSnapshot?.id, contextPopover?.contentViewController is EditorSchemaDetails {
                closeContextPopover()
            }
            surface.selectJSONSchema(newValue)
            updateSchemaButton()
        }
    }
    var comparison: EditorComparisonWindow?
    var openEditorComparison: EditorComparisonWindow?
    enum FileComparisonKind: Hashable { case disk, iCloudOriginal, googleDriveOriginal, connectedOriginal(String) }
    var fileComparisons: [FileComparisonKind: (source: EditorFileComparisonSource, view: EditorComparisonWindow)] = [:]
    enum CapturedComparison { case clipboard, replacements }
    var capturedComparisons: [CapturedComparison: EditorComparisonWindow] = [:]
    var contextPopover: NSPopover?
    var documentWorking = true
    var lastDocumentStatus = ""
    var commandNotice: (message: String, generation: UUID, language: TextSyntaxLanguage?)?
    var captureComparison: (@MainActor () -> EditorComparisonCapture?)?
    var diskComparisonSource: (() -> EditorFileComparisonSource?)?
    var iCloudComparisonSource: (() -> EditorFileComparisonSource?)?
    var googleDriveComparisonSource: (() -> EditorFileComparisonSource?)?
    var connectedOriginalComparison: (provider: String, source: () -> EditorFileComparisonSource?)?
    var readReferencedJSONSchema: (@MainActor @Sendable (String, Bool) async throws -> LocalJSONCheck.ReferencedSchemaRead)?
    var commandFinderStorage: EditorCommandFinder?
    var commandFinder: EditorCommandFinder {
        if let commandFinderStorage { return commandFinderStorage }
        let finder = EditorCommandFinder(owner: self); commandFinderStorage = finder
        return finder
    }
    var copyResults: [EditorTextCopyResult] = []
    var readOnlyPresentation = false
    var consumedSaveAnnouncement: UUID?
    var fileSidebar: EditorSidebarPresentation?
    var gitLineReview: GitLineReview?
    var gitFileHistory: GitFileHistoryWindow?
    var gitHistoryRequest: Task<Void, Never>?
    var gitRevisionEditor: NativeTextSnapshotController?
    var gitRevisionDiff: EditorComparisonWindow?
    var quickRunnerWindow: EditorQuickRunnerWindowController?
    var gitDiffGutterTask: Task<Void, Never>?
    var onEditedChanged: (() -> Void)?
    var onSwitchToEditMode: (() -> Void)?
    private let switchToEditButton = NSButton(title: "Edit File", target: nil, action: nil)

    var onSave: (() -> Void)?
    var onSaveAs: (() -> Void)?
    var onTextCopy: (() -> Void)?
    var onPublishICloudCopy: (() -> Void)?
    var canPublishICloudDraft: (() -> Bool)?
    var onReviewICloudCopies: (() -> Void)?
    var onPublishGoogleDriveCopy: (() -> Void)?
    var onSaveDropboxChanges: (() -> Void)?
    var canSaveDropboxChanges: (() -> Bool)?
    var connectedOriginalSaveProvider: String?
    var connectedOriginalSaveTitle: String?
    var onSaveConnectedOriginal: (() -> Void)?
    var canSaveConnectedOriginal: (() -> Bool)?
    var onPublishConnectedDraft: (() -> Void)?
    var canPublishConnectedDraft: (() -> Bool)?
    var connectedDraftProvider: EditorConnectedDraftProvider?
    var onReviewGoogleDriveCopies: (() -> Void)?
    var canPublishCloudCopy = false
    var canReviewCloudCopies = false
    var onTextCopyResults: ((UUID?) -> Void)?
    var onReload: (() -> Void)?
    var onActivate: (() -> Void)?
    var onRecovery: (() -> Void)?
    var onStop: (() -> Void)?
    var onLanguage: ((TextSyntaxLanguage) -> Void)?
    var onWrapping: (() -> Void)?
    var saveAsMenuTitle: String?
    var recoveryMenuTitle: String?
    var shouldClose: (() -> Bool)?
    var didClose: (() -> Void)?

    init(displayName: String, supportsFileSidebar: Bool = false, installChrome: (NSWindow) -> Void) {
        openSearchName = displayName
        let window = ToolWindowChrome.makeWindow(title: displayName + " — Traverse", size: .init(width: 920, height: 650),
            minimumSize: .init(width: 720, height: 440))
        super.init(window: window)
        window.delegate = self
        surface.setAccessibilityLabel("Text editor")
        surface.observesFileIndentation = true
        surface.usesNotebookOutline = (displayName as NSString).pathExtension.lowercased() == "ipynb"
        surface.textView.onCompleteLocalName = { [weak self] in self?.completeLocalName(nil) }
        for button in [saveButton, saveAsButton, cloudDraftButton, reloadButton, recoveryButton, stopButton,
                       textCopyButton, textCopyResultsButton, beforeSaveButton, editedSaveButton] {
            button.bezelStyle = .rounded; button.target = self
        }
        saveButton.action = #selector(saveDocument(_:))
        saveAsButton.action = #selector(saveDocumentAs(_:))
        cloudDraftButton.action = #selector(publishGoogleDriveCopy(_:))
        cloudDraftButton.isHidden = true
        cloudDraftButton.isEnabled = false
        cloudDraftButton.setAccessibilityIdentifier("editor-publish-drive-draft")
        cloudDraftButton.setAccessibilityLabel("Publish New Google Drive Copy")
        reloadButton.action = #selector(reloadDocument(_:))
        recoveryButton.action = #selector(reviewVersions(_:))
        beforeSaveButton.action = #selector(reviewBeforeSave(_:))
        editedSaveButton.action = #selector(reviewEditedSave(_:))
        beforeSaveButton.setAccessibilityIdentifier("editor-refused-before")
        editedSaveButton.setAccessibilityIdentifier("editor-refused-edited")
        beforeSaveButton.toolTip = "Review the retained starting text for this unsubmitted Save."
        editedSaveButton.toolTip = "Review the exact text captured for this unsubmitted Save, including when you typed afterward."
        beforeSaveButton.isHidden = true; editedSaveButton.isHidden = true
        stopButton.action = #selector(stopDocumentWork(_:))
        textCopyButton.action = #selector(saveTextCopy(_:))
        textCopyResultsButton.action = #selector(showTextCopyResults(_:))
        saveButton.setAccessibilityIdentifier("editor-save")
        saveAsButton.setAccessibilityIdentifier("editor-save-as")
        reloadButton.setAccessibilityIdentifier("editor-reload")
        recoveryButton.setAccessibilityIdentifier("editor-versions")
        stopButton.setAccessibilityIdentifier("editor-stop")
        textCopyButton.setAccessibilityIdentifier("editor-save-text-copy")
        textCopyResultsButton.setAccessibilityIdentifier("editor-text-copy-results")
        wrapping.state = .on; wrapping.target = self; wrapping.action = #selector(toggleWrap(_:))
        language.addItems(withTitles: TextSyntaxLanguage.allCases.map(\.title))
        language.target = self; language.action = #selector(changeLanguage(_:))
        language.setAccessibilityLabel("Syntax language")
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let toolbar = commandBar
        let sourceViewport: NSView
        if supportsFileSidebar {
            let sidebar = EditorSidebarPresentation(text: surface)
            fileSidebar = sidebar
            sidebar.button.target = self
            sidebar.button.action = #selector(toggleEditorSidebar(_:))
            toolbar.addArrangedSubview(sidebar.button)
            sourceViewport = sidebar.split
        } else { sourceViewport = surface }
        let viewport = EditorDocumentViewport(source: sourceViewport, surface: surface)
        documentViewport = viewport
        documentPreviewButton.image = NSImage(systemSymbolName: "doc.richtext", accessibilityDescription: nil)
        documentPreviewButton.imagePosition = .imageOnly
        documentPreviewButton.bezelStyle = .recessed
        documentPreviewButton.target = self; documentPreviewButton.action = #selector(toggleDocumentPreview(_:))
        documentPreviewButton.isHidden = true
        documentPreviewButton.setAccessibilityIdentifier("editor-document-preview")
        documentPreviewButton.setAccessibilityLabel("Show Document Preview")
        documentPreviewButton.toolTip = "Show Document Preview"
        markdownFormatting.orientation = .horizontal
        markdownFormatting.spacing = 3
        markdownFormatting.setClippingResistancePriority(.defaultLow, for: .horizontal)
        markdownFormatting.isHidden = true
        markdownStylePicker.bezelStyle = .recessed
        markdownStylePicker.setAccessibilityIdentifier("editor-markdown-text-style")
        markdownStylePicker.setAccessibilityLabel("Markdown Text Style")
        markdownStylePicker.toolTip = "Choose Markdown line or selection formatting"
        markdownStylePicker.addItem(withTitle: "Text Style")
        markdownBlockStyleItems().forEach { markdownStylePicker.menu?.addItem($0) }
        markdownStylePicker.menu?.addItem(.separator())
        markdownInlineItems(shortcuts: false).forEach { markdownStylePicker.menu?.addItem($0) }
        markdownFormatting.addArrangedSubview(markdownStylePicker)
        for style in EditorMarkdownFormat.allCases {
            let button = NSButton(title: style.title, target: self, action: #selector(formatMarkup(_:)))
            button.image = NSImage(systemSymbolName: style.symbol, accessibilityDescription: nil)
            button.imagePosition = button.image == nil ? .noImage : .imageOnly
            button.bezelStyle = .recessed
            button.tag = style.rawValue
            button.setAccessibilityIdentifier("editor-markdown-\(style.symbol)")
            button.setAccessibilityLabel(style.title)
            button.toolTip = style.key.isEmpty ? style.title : "\(style.title) (⌘\(style.key.uppercased()))"
            markdownFormatting.addArrangedSubview(button)
            markdownFormatting.setVisibilityPriority(.detachOnlyIfNecessary, for: button)
        }
        markdownLinkButton.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        markdownLinkButton.imagePosition = .imageOnly
        markdownLinkButton.bezelStyle = .recessed
        markdownLinkButton.target = self; markdownLinkButton.action = #selector(insertMarkupLink(_:))
        markdownLinkButton.setAccessibilityIdentifier("editor-markdown-link")
        markdownLinkButton.setAccessibilityLabel("Insert Markdown Link")
        markdownLinkButton.toolTip = "Insert Markdown Link (⌘K)"
        markdownFormatting.addArrangedSubview(markdownLinkButton)
        markdownFormatting.setVisibilityPriority(.detachOnlyIfNecessary, for: markdownLinkButton)
        htmlTagPicker.bezelStyle = .recessed
        htmlTagPicker.setAccessibilityIdentifier("editor-html-tags")
        htmlTagPicker.setAccessibilityLabel("HTML Tags")
        htmlTagPicker.toolTip = "Wrap the selection in an HTML element or insert its tags at the caret"
        htmlTagPicker.addItem(withTitle: "HTML Tags")
        htmlTagItems().forEach { htmlTagPicker.menu?.addItem($0) }
        htmlTagPicker.isHidden = true
        documentTools.orientation = .horizontal
        documentTools.spacing = 4
        documentTools.isHidden = true
        formatDocumentButton.action = #selector(formatDocumentFromToolbar(_:))
        formatDocumentButton.setAccessibilityIdentifier("editor-format-json")
        formatDocumentButton.setAccessibilityLabel("Format JSON")
        formatDocumentButton.toolTip = "Format the JSON draft"
        checkDocumentButton.action = #selector(checkDocumentFromToolbar(_:))
        sortRowsButton.action = #selector(sortDelimitedRows(_:))
        sortRowsButton.setAccessibilityIdentifier("editor-sort-table")
        sortRowsButton.setAccessibilityLabel("Sort Rows")
        sortRowsButton.toolTip = "Sort whole rows by a column"
        for button in [formatDocumentButton, checkDocumentButton, sortRowsButton] {
            button.target = self
            button.bezelStyle = .recessed
            documentTools.addArrangedSubview(button)
        }
        for view in [saveButton, cloudDraftButton, saveAsButton, reloadButton, recoveryButton, stopButton, spacer,
                     documentTools, markdownFormatting, htmlTagPicker, documentPreviewButton] as [NSView] {
            toolbar.addArrangedSubview(view)
        }
        for button in [saveAsButton, reloadButton, recoveryButton, cloudDraftButton] {
            toolbar.setVisibilityPriority(.detachOnlyIfNecessary, for: button)
        }
        toolbar.orientation = .horizontal; toolbar.spacing = 8
        toolbar.distribution = .fill; toolbar.alignment = .centerY
        toolbar.setClippingResistancePriority(.defaultHigh, for: .horizontal)
        locationLabel.font = .systemFont(ofSize: 11)
        locationLabel.textColor = .secondaryLabelColor
        locationLabel.lineBreakMode = .byTruncatingMiddle
        locationLabel.maximumNumberOfLines = 1; locationLabel.isSelectable = true
        locationLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        locationLabel.setAccessibilityIdentifier("editor-location")
        locationLabel.setAccessibilityLabel("Editing location")
        locationIcon.contentTintColor = .secondaryLabelColor
        locationIcon.setAccessibilityElement(false)
        locationIcon.widthAnchor.constraint(equalToConstant: 14).isActive = true
        locationIcon.heightAnchor.constraint(equalToConstant: 14).isActive = true
        locationRow.addArrangedSubview(locationIcon); locationRow.addArrangedSubview(locationLabel)
        scrollContextButton.isBordered = false
        scrollContextButton.alignment = .right
        scrollContextButton.isHidden = true
        scrollContextButton.imagePosition = .imageLeading
        scrollContextButton.contentTintColor = .secondaryLabelColor
        scrollContextButton.cell?.lineBreakMode = .byTruncatingHead
        scrollContextButton.font = .systemFont(ofSize: 11, weight: .semibold)
        scrollContextButton.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        scrollContextButton.setAccessibilityIdentifier("editor-scroll-context")
        scrollContextButton.target = self
        scrollContextButton.action = #selector(goToVisibleScope(_:))
        locationRow.addArrangedSubview(scrollContextButton)
        scrollContextButton.widthAnchor.constraint(lessThanOrEqualTo: locationRow.widthAnchor, multiplier: 0.46).isActive = true
        scrollContextButton.heightAnchor.constraint(equalTo: locationIcon.heightAnchor).isActive = true
        scrollFoldButton.isBordered = false
        scrollFoldButton.imagePosition = .imageOnly
        scrollFoldButton.contentTintColor = .secondaryLabelColor
        scrollFoldButton.isHidden = true
        scrollFoldButton.setAccessibilityIdentifier("editor-fold-visible-scope")
        scrollFoldButton.target = self
        scrollFoldButton.action = #selector(toggleVisibleScopeFold(_:))
        locationRow.addArrangedSubview(scrollFoldButton)
        scrollFoldButton.widthAnchor.constraint(equalToConstant: 18).isActive = true
        scrollFoldButton.heightAnchor.constraint(equalTo: locationIcon.heightAnchor).isActive = true
        surface.onScrollContextChanged = { [weak self] in self?.displayScrollContext($0) }
        surface.onReviewUnsavedLine = { [weak self] in self?.reviewUnsavedLine($0) == true }
        surface.onUnsavedLineBaselineChanged = { [weak self] in
            if self?.contextPopover?.contentViewController is EditorUnsavedChangePreview { self?.closeContextPopover() }
            self?.documentViewport?.preview?.structure?.updateLineChanges(nil)
        }
        locationRow.orientation = .horizontal; locationRow.spacing = 6; locationRow.alignment = .centerY
        locationRow.isHidden = true
        banner.maximumNumberOfLines = 6; banner.textColor = .secondaryLabelColor
        banner.font = .systemFont(ofSize: 12); banner.isSelectable = true
        banner.setContentHuggingPriority(.defaultLow, for: .horizontal)
        diskCompareButton.target = self; diskCompareButton.action = #selector(compareWithDisk(_:))
        diskCompareButton.bezelStyle = .inline
        diskCompareButton.toolTip = "Compare the saved file with this editor without changing either."
        diskCompareButton.isHidden = true
        bannerRow.addArrangedSubview(banner); bannerRow.addArrangedSubview(diskCompareButton)
        bannerRow.orientation = .horizontal; bannerRow.spacing = 10; bannerRow.alignment = .centerY
        bannerRow.isHidden = true
        // Two native rows keep the complete labels available at minimum width
        // and larger interface sizes, without squeezing four actions together.
        refusedActions.addArrangedSubview(beforeSaveButton); refusedActions.addArrangedSubview(editedSaveButton)
        copyActions.addArrangedSubview(textCopyButton); copyActions.addArrangedSubview(textCopyResultsButton)
        for row in [refusedActions, copyActions] {
            row.orientation = .horizontal; row.spacing = 8; row.alignment = .centerY
            recoveryActions.addArrangedSubview(row)
        }
        refusedActions.isHidden = true; copyActions.isHidden = true
        recoveryActions.orientation = .vertical; recoveryActions.spacing = 8; recoveryActions.alignment = .leading
        recoveryActions.isHidden = true
        textCopyButton.isHidden = true; textCopyButton.isEnabled = false
        textCopyResultsButton.isHidden = true; textCopyResultsButton.isEnabled = false
        let statusSpacer = NSView(); statusSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        issuesButton.isBordered = false
        issuesButton.isHidden = true
        InterfaceMetrics.setFont(issuesButton, base: .systemFont(ofSize: 11, weight: .semibold))
        issuesButton.image = NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: nil)
        issuesButton.imagePosition = .imageLeading
        issuesButton.target = self
        issuesButton.action = #selector(openIssues(_:))
        issuesButton.setAccessibilityIdentifier("editor-issues")
        repairIssueButton.bezelStyle = .rounded
        repairIssueButton.controlSize = .small
        repairIssueButton.isHidden = true
        repairIssueButton.target = self
        repairIssueButton.action = #selector(repairIssueAtCaret(_:))
        repairIssueButton.setAccessibilityIdentifier("editor-repair-issue")
        surface.onDiagnosticsChanged = { [weak self] in self?.displayDiagnostics($0) }
        schemaButton.isBordered = false
        schemaButton.isHidden = true
        schemaButton.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)
        schemaButton.imagePosition = .imageTrailing
        schemaButton.target = self
        schemaButton.action = #selector(showSchemaMenu(_:))
        schemaButton.setAccessibilityIdentifier("editor-json-schema")
        schemaButton.setAccessibilityLabel("JSON Schema")
        InterfaceMetrics.setFont(schemaButton, base: .systemFont(ofSize: 11, weight: .medium))
        format.title = "UTF-8 · LF"
        format.isBordered = false
        format.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)
        format.imagePosition = .imageTrailing
        format.isEnabled = false
        format.target = self
        format.action = #selector(showLineEndingMenu(_:))
        format.setAccessibilityIdentifier("editor-line-endings")
        format.setAccessibilityLabel("Encoding and line endings")
        format.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        InterfaceMetrics.setFont(format, base: .systemFont(ofSize: 11))
        indentationButton.isBordered = false
        indentationButton.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)
        indentationButton.imagePosition = .imageTrailing
        indentationButton.target = self
        indentationButton.action = #selector(showIndentationMenu(_:))
        indentationButton.setAccessibilityIdentifier("editor-indentation")
        indentationButton.setAccessibilityLabel("Indentation")
        InterfaceMetrics.setFont(indentationButton, base: .systemFont(ofSize: 11, weight: .medium))
        surface.onIndentationChanged = { [weak self] in self?.updateIndentationButton() }
        updateIndentationButton()
        position.title = "Ln 1, Col 1"
        position.isBordered = false
        position.contentTintColor = .secondaryLabelColor
        position.target = self
        position.action = #selector(showDocumentStatistics(_:))
        position.setAccessibilityIdentifier("editor-position-and-statistics")
        position.setAccessibilityLabel("Document statistics")
        position.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        InterfaceMetrics.setFont(position, base: .monospacedDigitSystemFont(ofSize: 11, weight: .regular))
        diagnosticActions.addArrangedSubview(issuesButton)
        diagnosticActions.addArrangedSubview(repairIssueButton)
        diagnosticActions.orientation = .horizontal; diagnosticActions.spacing = 6; diagnosticActions.alignment = .centerY
        diagnosticActions.isHidden = true
        let bottom = NSStackView(views: [status, statusSpacer, diagnosticActions, schemaButton, position, format, indentationButton, wrapping, language])
        bottom.orientation = .horizontal; bottom.spacing = 10; bottom.alignment = .centerY
        status.font = .systemFont(ofSize: 11); status.textColor = .secondaryLabelColor
        status.setAccessibilityIdentifier("editor-status")
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.widthAnchor.constraint(greaterThanOrEqualToConstant: 68).interfaceScaled.isActive = true
        // Leave room for the result even when the language menu has long titles.
        language.setContentCompressionResistancePriority(.init(rawValue: 240), for: .horizontal)
        language.widthAnchor.constraint(greaterThanOrEqualToConstant: 72).interfaceScaled.isActive = true
        bottom.setVisibilityPriority(.detachOnlyIfNecessary, for: format)
        let separator = NSBox(); separator.boxType = .separator
        let layout = NSStackView(views: [toolbar, locationRow, bannerRow, recoveryActions, viewport, separator, bottom])
        layout.orientation = .vertical; layout.spacing = 10; layout.alignment = .leading
        layout.translatesAutoresizingMaskIntoConstraints = false
        guard let content = window.contentView else { preconditionFailure("Native editor content") }
        content.addSubview(layout)
        NSLayoutConstraint.activate([
            layout.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            layout.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),
            layout.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            layout.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            viewport.heightAnchor.constraint(greaterThanOrEqualToConstant: 120)
        ])
        for view in [toolbar, locationRow, bannerRow, recoveryActions, viewport, separator, bottom] {
            view.widthAnchor.constraint(equalTo: layout.widthAnchor).isActive = true
        }
        surface.setContentHuggingPriority(.defaultLow, for: .vertical)
        viewport.setContentHuggingPriority(.defaultLow, for: .vertical)
        surface.onCaret = { [weak self] value in
            guard let self else { return }
            if let details = contextPopover?.contentViewController as? EditorSchemaDetails,
               details.generation != surface.generation || details.selection != surface.textView.selectedRange() {
                closeContextPopover()
            }
            if let stats = contextPopover?.contentViewController as? EditorTextStatisticsPopover,
               stats.generation != surface.generation || stats.format != surface.documentFormat
                   || stats.ranges != surface.textView.selectedRanges.map(\.rangeValue) {
                closeContextPopover()
            }
            if let selection = surface.occurrenceSelection {
                let hasSelectionLength = selection.ranges.contains { $0.length > 0 }
                position.title = hasSelectionLength
                    ? "\(selection.ranges.count.formatted()) occurrences selected"
                    : "\(selection.ranges.count.formatted()) cursors"
            } else if surface.textView.selectedRanges.count > 1 {
                position.title = "\(surface.textView.selectedRanges.count.formatted()) cursors"
            } else if let value {
                let selectedRange = surface.textView.selectedRange()
                if selectedRange.length > 0, surface.textView.selectedRanges.count == 1 {
                    let ns = surface.textView.string as NSString
                    let clampedLength = min(selectedRange.length, max(0, ns.length - selectedRange.location))
                    let slice = clampedLength > 0 ? ns.substring(with: NSRange(location: selectedRange.location, length: clampedLength)) : ""
                    let lineCount = slice.reduce(into: 1) { count, ch in if ch == "\n" { count += 1 } }
                    if lineCount > 1 {
                        position.title = "Ln \(value.line), Col \(value.column) · \(lineCount.formatted()) lines, \(clampedLength.formatted()) sel"
                    } else {
                        position.title = "Ln \(value.line), Col \(value.column) · \(clampedLength.formatted()) sel"
                    }
                } else {
                    position.title = "Ln \(value.line), Col \(value.column)"
                }
            } else {
                position.title = "Updating position…"
            }
            position.toolTip = "Show document and selection statistics"
            position.setAccessibilityValue(position.title)
            fileSidebar?.files?.updateOutlineCaret()
            updateIssueRepair()
            updateMarkdownFormatting()
        }
        surface.onNavigationJump = { [weak self] position in
            guard let self, let location = EditorDocumentNavigation.shared.location(in: self, position: position) else { return }
            EditorDocumentNavigation.shared.record(location)
        }
        surface.find.onPreviewReplacement = { [weak self] in self?.showReplacementPreview($0) == true }
        surface.lineCommands.onNotice = { [weak self] notice in
            self?.reportNavigation(notice.message)
        }
        stopButton.isHidden = true; recoveryButton.isHidden = true
        installChrome(window)
        ToolWindowChrome.position(window, relativeTo: NSApp.keyWindow ?? NSApp.mainWindow)
    }
    required init?(coder: NSCoder) { nil }

    @objc func toggleEditorSidebar(_ sender: Any?) {
        guard !closing, window?.isKeyWindow == true else { return }
        fileSidebar?.toggle()
    }

    var canNavigateEditorAreas: Bool {
        !closing && navigationChoice == nil && window?.isKeyWindow == true && window?.attachedSheet == nil
            && !surface.textView.hasMarkedText() && (window?.firstResponder as? NSTextView)?.hasMarkedText() != true
    }

    @objc func moveEditorFocus(_ sender: NSMenuItem) {
        guard canNavigateEditorAreas, let window else { return }
        guard let preview = documentViewport?.preview else { fileSidebar?.moveFocus(); return }
        let text = surface.textView
        let rendered = preview.focusTarget
        let sidebar = fileSidebar?.isShown == true ? fileSidebar?.files : nil
        let outline: NSView? = sidebar?.outline
        let responder = window.firstResponder
        let backward = sender.tag == EditorJumpDirection.previous.rawValue
        let next: NSView
        if responder === text {
            next = backward ? (outline ?? rendered) : rendered
        } else if (responder as? NSView)?.isDescendant(of: preview) == true {
            next = backward ? text : (outline ?? text)
        } else if sidebar?.ownsFocus(responder) == true {
            next = backward ? rendered : text
        } else {
            next = text
        }
        window.makeFirstResponder(next)
    }

    @objc func showSidebarMode(_ item: NSMenuItem) {
        guard !closing, window?.isKeyWindow == true, let mode = EditorSidebarMode(rawValue: item.tag) else { return }
        fileSidebar?.showMode(mode)
    }

    @objc func revealCurrentFile(_ sender: Any?) {
        guard !closing, window?.isKeyWindow == true, let fileSidebar, fileSidebar.canToggle else { return }
        fileSidebar.showMode(.files)
        fileSidebar.files?.revealCurrentFile()
    }

    var navigationStatus: String { status.stringValue }

    func reportNavigation(_ message: String) {
        commandNotice = (message, surface.generation, selectedSyntaxLanguage)
        status.stringValue = message
        status.toolTip = message
        status.textColor = .labelColor
    }

    @objc func showCurrentGitHistory(_ sender: Any?) {
        guard !closing, window?.isKeyWindow == true, let files = fileSidebar?.files,
              let url = files.currentHistoryFile else { return }
        files.onHistory?(url)
    }

    @objc func reviewCurrentGitStagedChanges(_ sender: Any?) { showCurrentGitFolderReview(.index) }
    @objc func compareCurrentGitWorkingFolder(_ sender: Any?) { showCurrentGitFolderReview(.working) }
    @objc func stageSavedGitFile(_ sender: Any?) {
        if canEditGitIndex { fileSidebar?.files?.onGitIndexAction?(.stageSavedFile) }
    }
    @objc func unstageCurrentGitFile(_ sender: Any?) {
        if canEditGitIndex { fileSidebar?.files?.onGitIndexAction?(.unstage) }
    }

    var canEditGitIndex: Bool {
        !closing && !documentWorking && !readOnlyPresentation && gitHistoryRequest == nil
            && window?.isKeyWindow == true && window?.attachedSheet == nil && !surface.textView.hasMarkedText()
            && fileSidebar?.files?.currentHistoryFile != nil && fileSidebar?.files?.onGitIndexAction != nil
            && !ApplicationFileActivity.gate.isClosed
    }

    func editGitIndex(_ action: GitIndexEditAction, for url: URL, fileSystem: LocalFileSystem,
                      access: FolderAccessController, settings: BrowserSettings, matchingSavedText: LocalTextReadToken?,
                      hasUnsavedEdits: @escaping @MainActor () -> Bool, isCurrent: @escaping @MainActor () -> Bool) {
        guard canEditGitIndex else { return }
        requestGitReview(for: url, fileSystem: fileSystem, access: access, settings: settings) { [weak self] review, path, parent in
            guard let self, isCurrent() else { return }
            do {
                let outcome = try await GitIndexEditFlow.run(action, path: path, using: review, in: parent,
                    hasUnsavedEdits: hasUnsavedEdits, matchingSavedText: matchingSavedText) {
                        !self.closing && parent.isKeyWindow && isCurrent() && !ApplicationFileActivity.gate.isClosed
                    }
                if let notice = outcome.notice(for: action) { reportNavigation(notice) }
            } catch is CancellationError { return }
            catch { reportNavigation(GitIndexEditFlow.message(for: error)) }
        }
    }

    func showCurrentGitFolderReview(_ mode: GitComparisonModel.Mode) {
        guard !closing, window?.isKeyWindow == true, let files = fileSidebar?.files,
              let url = files.currentHistoryFile else { return }
        files.onFolderReview?(url, mode)
    }

    @objc func chooseCurrentGitRevision(_ sender: Any?) {
        showGitRevisionChoices(.openOrCompare)
    }

    @objc func compareCurrentGitRevisions(_ sender: Any?) {
        showGitRevisionChoices(.comparePair)
    }

    @objc func compareEditorWithGit(_ sender: NSMenuItem) {
        guard let intent = EditorGitRevisionIntent(rawValue: sender.tag), intent == .compareHead || intent == .compareIndex else { return }
        showGitRevisionChoices(intent)
    }

    @objc func chooseCurrentGitWorktree(_ sender: Any?) {
        guard !closing, window?.isKeyWindow == true, let files = fileSidebar?.files, let url = files.currentHistoryFile else { return }
        files.onWorktree?(url)
    }

    func showGitRevisionChoices(_ intent: EditorGitRevisionIntent) {
        guard !closing, window?.isKeyWindow == true, let files = fileSidebar?.files,
              let url = files.currentHistoryFile else { return }
        files.onRevision?(url, intent)
    }

    func openGitHistory(for url: URL, fileSystem: LocalFileSystem, access: FolderAccessController, settings: BrowserSettings) {
        requestGitReview(for: url, fileSystem: fileSystem, access: access, settings: settings) { [weak self] access, path, parent in
            guard let self else { return }
            if let gitFileHistory, gitFileHistory.matches(access.location, path: path) { gitFileHistory.present(); return }
            gitFileHistory?.window?.performClose(nil)
            let review = GitFileHistoryWindow(parent: parent, settings: settings, access: access, path: path,
                local: ApplicationLocalTextEditors.shared.reviewSource(for: url))
            gitFileHistory = review
            review.didClose = { [weak self, weak review] in if self?.gitFileHistory === review { self?.gitFileHistory = nil } }
            review.present()
        }
    }

    func openGitFolderReview(for url: URL, mode: GitComparisonModel.Mode, fileSystem: LocalFileSystem,
                             access: FolderAccessController, settings: BrowserSettings, workspace: BrowserWorkspaceController) {
        requestGitReview(for: url, fileSystem: fileSystem, access: access, settings: settings) { [weak self, weak workspace] review, _, parent in
            guard self?.fileSidebar?.files?.currentHistoryFile == url, let workspace, !workspace.isClosing else { return }
            workspace.presentGitComparison(access: review, parent: parent, settings: settings, mode: mode)
        }
    }

    func chooseGitRevision(for url: URL, intent: EditorGitRevisionIntent,
                           fileSystem: LocalFileSystem, access: FolderAccessController, settings: BrowserSettings,
                           capture: @escaping @MainActor () -> EditorComparisonCapture.Side?) {
        requestGitReview(for: url, fileSystem: fileSystem, access: access, settings: settings) { [weak self] access, path, parent in
            guard let self else { return }
            @MainActor func compareBuffer(with label: String, detail: String,
                                        read: @escaping @MainActor () async throws -> EditorComparisonCapture.Side) async {
                guard !closing, parent.isVisible, parent.isKeyWindow || NSApp.keyWindow == nil,
                      settings.showsGitControls else { return }
                await presentGitRevisionDiff(parent: parent, settings: settings,
                    labels: .init(title: "Git Text Diff", source: path.display, left: label,
                        right: "Editor Buffer · " + url.lastPathComponent, detail: detail, refresh: "Refresh")) {
                    guard let text = capture() else {
                        throw EditorComparisonLoadFailure.unavailable("The editor’s current text is unavailable.")
                    }
                    return .init(left: try await read(), right: text)
                }
            }
            do {
                if intent == .compareHead || intent == .compareIndex {
                    let language = EditorOpeningSupport.syntax(forFilename: url.lastPathComponent)
                    if intent == .compareHead {
                        let (version, contents) = try await access.versionText(path: path, at: .head)
                        guard let source = version.editorTextSource else {
                            reportNavigation("HEAD has no comparable file at this path.")
                            return
                        }
                        let text = try contents ?? .original(Data())
                        let before = EditorComparisonCapture.Side(text: text.text, format: text.format, language: language)
                        await compareBuffer(with: "HEAD · " + source.label,
                            detail: "This comparison keeps the selected HEAD commit. Refresh rereads the editor.") { before }
                    } else {
                        await compareBuffer(with: "Git Index", detail: "Refresh reads the current Git index and the editor again.") {
                            do {
                                let staged = try await access.indexText(for: url)
                                return .init(text: staged.text, format: staged.format, language: language)
                            } catch is CancellationError { throw CancellationError() }
                            catch { throw EditorComparisonLoadFailure.unavailable(GitReviewAccess.message(for: error)) }
                        }
                    }
                    return
                }
                let catalog = try await access.catalog()
                try Task.checkCancellation()
                let options = GitRevisionOption.choices(catalog)
                if intent == .comparePair {
                    guard let pair = await GitFileRevisionPair.choose(filename: path.display, choices: options, in: parent) else { return }
                    try Task.checkCancellation()
                    let comparison = try await pair.resolve(path: path, using: access)
                    await presentGitRevisionDiff(parent: parent, settings: settings, labels: comparison.labels, capture: comparison.read)
                    return
                }
                enum Intent: Sendable { case compare, open }
                let open = GitFileRevisionSheet<Intent>.Command(title: "Open Version", intent: .open)
                let compare = GitFileRevisionSheet<Intent>.Command(title: "Compare with Editor", intent: .compare)
                let canCompare = capture() != nil
                let sheet = GitFileRevisionSheet(filename: url.lastPathComponent, choices: options,
                    primary: canCompare ? compare : open, alternate: canCompare ? open : nil)
                guard let choice = await sheet.choose(in: parent) else { return }
                try Task.checkCancellation()
                switch choice.intent {
                case .open:
                    let (version, contents) = try await access.versionText(path: path, at: choice.revision.revision)
                    try Task.checkCancellation()
                    guard !closing, parent.isVisible else { return }
                    guard let contents, let member = version.editorTextSource?.member else {
                        reportNavigation("The selected revision has no readable text file at this path.")
                        return
                    }
                    await gitRevisionEditor?.closeAndDrain()
                    try Task.checkCancellation()
                    let viewer = NativeTextSnapshotController.gitVersion(text: contents, member: member, commit: version.commit,
                        access: access, settings: settings, parent: parent)
                    gitRevisionEditor = viewer
                    viewer.didClose = { [weak self, weak viewer] _ in if self?.gitRevisionEditor === viewer { self?.gitRevisionEditor = nil } }
                    viewer.show()
                case .compare:
                    let version = try await access.version(path: path, at: choice.revision.revision)
                    try Task.checkCancellation()
                    guard !closing, parent.isVisible else { return }
                    guard let source = version.editorTextSource else {
                        reportNavigation("The selected revision has no comparable file at this path.")
                        return
                    }
                    await compareBuffer(with: source.label,
                        detail: "Compare this pinned Git revision with the open editor. Refresh captures the editor text again.") {
                        try await access.committedSide(source.member)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                reportNavigation(GitReviewAccess.message(for: error))
            }
        }
    }

    func chooseGitWorktree(for url: URL, fileSystem: LocalFileSystem, access: FolderAccessController,
                           settings: BrowserSettings, capture: @escaping @MainActor () -> EditorComparisonCapture.Side?,
                           open: @escaping @MainActor (GitWorktreeFile, NSWindow, EditorDocumentNavigation.Location?) -> Void) {
        enum Intent: Sendable { case open, compare }
        let origin = EditorDocumentNavigation.shared.location(in: self)
        requestGitReview(for: url, fileSystem: fileSystem, access: access, settings: settings) { [weak self] review, path, parent in
            guard let self else { return }
            do {
                let listing = try await review.worktrees()
                try Task.checkCancellation()
                guard parent.isKeyWindow, parent.attachedSheet == nil, settings.showsGitControls,
                      fileSidebar?.files?.currentHistoryFile == url else { return }
                guard let choice = await GitWorktreeSheet<Intent>.choose(listing, title: "File in Git Worktree", file: url.lastPathComponent,
                    primary: .init(title: "Open File", destination: .open, identifier: "git-worktree-file"),
                    alternate: .init(title: "Compare with Editor", destination: .compare, identifier: "git-worktree-compare",
                                     enabled: capture() != nil), in: parent) else { return }
                let file = try await review.worktreeFile(path, in: choice.worktree)
                try Task.checkCancellation()
                guard !closing, parent.isVisible, parent.isKeyWindow, settings.showsGitControls,
                      fileSidebar?.files?.currentHistoryFile == url else { return }
                switch choice.destination {
                case .open: open(file, parent, origin)
                case .compare:
                    guard capture() != nil else { return }
                    let peerBuffer = ApplicationLocalTextEditors.shared.capturedEditorSource(for: file.url)
                    let label = file.head.displayName + " · " + (peerBuffer == nil ? "On Disk" : "Editor Buffer")
                    let language = EditorOpeningSupport.syntax(forFilename: file.url.lastPathComponent)
                    await presentGitRevisionDiff(parent: parent, settings: settings,
                        labels: .init(title: "Worktree Text Diff", source: path.display, left: "Current Editor",
                            right: label, detail: "Compare the current editor with the same path in another checkout.", refresh: "Refresh")) {
                        let result = try await review.worktreeFile(path, in: choice.worktree, readingText: peerBuffer == nil)
                        try Task.checkCancellation()
                        guard let first = capture() else {
                            throw EditorComparisonLoadFailure.unavailable("The original editor’s text is unavailable.")
                        }
                        if let peerBuffer {
                            guard let second = peerBuffer() else {
                                throw EditorComparisonLoadFailure.unavailable("The other editor closed or moved. Open a new comparison.")
                            }
                            return .init(left: first, right: second)
                        }
                        guard let contents = result.text else { throw GitInspectionFailure.worktreeFileUnavailable }
                        return .init(left: first, right: .init(text: contents.text, format: contents.format, language: language))
                    }
                }
            } catch is CancellationError { return }
            catch { reportNavigation(GitReviewAccess.message(for: error)) }
        }
    }

    func presentGitRevisionDiff(parent: NSWindow, settings: BrowserSettings, labels: EditorComparisonWindow.Labels,
                                        capture: @escaping @MainActor () async throws -> EditorComparisonCapture) async {
        await gitRevisionDiff?.closeAndDrain()
        guard !Task.isCancelled, !closing, parent.isVisible else { return }
        let view = EditorComparisonWindow(relativeTo: parent, settings: settings,
            pointSize: surface.textView.font?.pointSize ?? 13, labels: labels, capture: capture)
        gitRevisionDiff = view
        view.didClose = { [weak self, weak view] in if self?.gitRevisionDiff === view { self?.gitRevisionDiff = nil } }
        view.present()
    }

    func requestGitReview(for url: URL, fileSystem: LocalFileSystem, access: FolderAccessController,
                                  settings: BrowserSettings,
                                  action: @escaping @MainActor (GitReviewAccess, GitSnapshotPath, NSWindow) async -> Void) {
        guard !closing, gitHistoryRequest == nil, window?.isKeyWindow == true, window?.attachedSheet == nil,
              settings.showsGitControls else { return }
        let navigator = fileSidebar?.files
        let previousStatus = status.stringValue
        let opening = "Opening Git review…"
        reportNavigation(opening)
        gitHistoryRequest = Task { [weak self, weak navigator] in
            await navigator?.pauseGitBadges()
            defer {
                navigator?.resumeGitBadges()
                if self?.status.stringValue == opening { self?.reportNavigation(previousStatus) }
                self?.gitHistoryRequest = nil
            }
            let checkout = try? await GitReviewAccess.discover(in: url.deletingLastPathComponent(), fileSystem: fileSystem, access: access)
            guard let self else { return }
            guard !Task.isCancelled, !closing, let parent = window, parent.isKeyWindow, parent.attachedSheet == nil else { return }
            guard let location = checkout?.location, let path = location.filePath(for: url),
                  let reviewAccess = GitReviewAccess(location: location, fileSystem: fileSystem, access: access) else {
                reportNavigation("Git revisions could not be found for this file.")
                return
            }
            await action(reviewAccess, path, parent)
        }
    }

    /// Presentation only; the document owner still supplies the copy action.
    func configureLocalCopyPresentation() {
        saveAsButton.title = "Save Local Copy…"
        saveAsMenuTitle = saveAsButton.title
        saveAsButton.toolTip = "Create a new text file on your Mac. The server file stays unchanged."
    }

    /// Only the remote document owner can offer exact refused-capture reads.
    func configureRefusedReview(available: Bool, enabled: Bool) {
        let available = available && !readOnlyPresentation
        for button in [beforeSaveButton, editedSaveButton] {
            button.isHidden = !available; button.isEnabled = available && enabled
        }
        refusedActions.isHidden = !available
        recoveryActions.isHidden = !available && copyActions.isHidden
        if available && recoveryButton.title == "Review Versions…" { recoveryButton.title = "All Saved Versions…" }
    }

    func configureICloudDraft(folderName: String) {
        let folder = folderName.components(separatedBy: .newlines).joined(separator: " ")
        cloudDraftButton.isHidden = false
        cloudDraftButton.title = "Publish to iCloud…"
        cloudDraftButton.action = #selector(publishICloudCopy(_:))
        cloudDraftButton.setAccessibilityIdentifier("editor-publish-icloud-draft")
        cloudDraftButton.setAccessibilityLabel("Publish New iCloud Copy")
        cloudDraftButton.toolTip = "Publish a new copy to \(folder) in iCloud Drive. Save keeps your local draft up to date."
    }

    func configureGoogleDriveDraft(folderName: String) {
        cloudDraftButton.isHidden = false
        cloudDraftButton.toolTip = "Publish a new copy to \(folderName) in Google Drive. Save keeps your local draft up to date."
    }

    func configureDropboxDraft() {
        cloudDraftButton.isHidden = false
        cloudDraftButton.title = "Save to Dropbox…"
        cloudDraftButton.action = #selector(saveDropboxChanges(_:))
        cloudDraftButton.setAccessibilityIdentifier("editor-save-dropbox-changes")
        cloudDraftButton.setAccessibilityLabel("Save Changes to Dropbox")
        cloudDraftButton.toolTip = "Save the captured text to the Dropbox version this local draft was opened from."
    }

    func configureConnectedDraft(_ provider: EditorConnectedDraftProvider, folderName: String?) {
        connectedDraftProvider = provider
        let name = provider.rawValue
        cloudDraftButton.isHidden = false
        cloudDraftButton.title = "Publish to \(name)…"
        cloudDraftButton.action = #selector(publishConnectedDraft(_:))
        cloudDraftButton.setAccessibilityIdentifier("editor-publish-\(name.lowercased())-draft")
        cloudDraftButton.setAccessibilityLabel("Publish New \(name) Copy")
        cloudDraftButton.toolTip = if let folderName {
            "Publish a new copy to \(folderName) in \(name). Save keeps your local draft up to date."
        } else {
            "Review the current \(name) folder before publishing a copy. Save keeps your local draft up to date."
        }
    }

    /// Immutable current-server snapshots have no writing or export handlers.
    /// Keep the native Find, selection, syntax and line-navigation surface.
    func configureReadOnlyPresentation(onSwitchToEditMode: (() -> Void)? = nil) {
        readOnlyPresentation = true
        self.onSwitchToEditMode = onSwitchToEditMode
        surface.textView.isEditable = false
        indentationButton.isHidden = true
        format.image = nil
        updateIssueRepair()
        for button in [saveButton, saveAsButton, cloudDraftButton, reloadButton, recoveryButton, stopButton,
                       textCopyButton, textCopyResultsButton] {
            button.isHidden = true; button.isEnabled = false
        }
        if onSwitchToEditMode != nil {
            switchToEditButton.title = "Edit File"
            switchToEditButton.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: "Edit File")
            switchToEditButton.imagePosition = .imageLeading
            switchToEditButton.bezelStyle = .rounded
            switchToEditButton.controlSize = .small
            switchToEditButton.target = self
            switchToEditButton.action = #selector(switchToEditModeClicked(_:))
            switchToEditButton.toolTip = "Open an editable copy of this file in Traverse Editor"
            switchToEditButton.setAccessibilityIdentifier("editor-switch-to-edit")
            switchToEditButton.isHidden = false
            switchToEditButton.isEnabled = true
            if switchToEditButton.superview == nil {
                commandBar.insertArrangedSubview(switchToEditButton, at: 0)
            }
            commandBar.isHidden = false
        } else {
            switchToEditButton.isHidden = true
            commandBar.isHidden = true
        }
    }

    @objc private func switchToEditModeClicked(_ sender: Any?) {
        guard let handler = onSwitchToEditMode else { return }
        switchToEditButton.isEnabled = false
        handler()
    }

    /// Native menu equivalents remain scoped to this key editor window. The
    /// existing Explorer/Custom behavior decides whether Control aliases exist;
    /// no global monitor or rewriting of text input is involved.
    func bindPreferences(to settings: BrowserSettings) {
        keyboardSettings = settings
        synchronizeKeyboardBehavior()
        keyboardObservation = settings.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.synchronizeKeyboardBehavior() }
        }
        textSizeObservation = settings.$interfaceSize.removeDuplicates().dropFirst().sink { [weak self] size in
            self?.surface.applyInterfaceSize(size)
        }
    }
    func synchronizeKeyboardBehavior() {
        let enabled = keyboardSettings?.behavior.controlAliasesEnabled == true
        guard usesControlAliases != enabled else { return }
        usesControlAliases = enabled
        if ToolWindowMenuOwnership.owns(self), window?.isKeyWindow == true {
            ownMenu = ToolWindowMenuOwnership.claim(self) { makeMenu(base: $0) }
        }
    }

    enum Group {
        case local, connection(UUID)
        var identifier: NSWindow.TabbingIdentifier {
            switch self {
            case .local: .init("Traverse.Editor.Local")
            case .connection(let id): .init("Traverse.Editor.Connection." + id.uuidString)
            }
        }
    }
    /// AppKit owns the tab bar, drag-out and window layout. This changes only
    /// presentation: every document keeps its own buffer, Save and close owner.
    func presentEditor(in group: Group, arrangement: EditorWindowArrangement) {
        guard !closing, let window else { return }
        if !hasPresentedEditor {
            window.tabbingIdentifier = group.identifier
            // Explicit grouping avoids pulling a window into a different Space
            // or a group with an attached sheet. System mode stays user-owned.
            window.tabbingMode = arrangement == .system ? .automatic : .disallowed
            if arrangement == .tabs, let existing = NSApp.orderedWindows.first(where: {
                $0 !== window && $0.tabbingIdentifier == group.identifier && $0.isVisible
                    && $0.isOnActiveSpace && !$0.isMiniaturized && $0.attachedSheet == nil
            }) {
                existing.addTabbedWindow(window, ordered: .above)
            }
            hasPresentedEditor = true
        }
        // Joining a native tab group changes the content geometry before the
        // new window becomes key. Settle that geometry before NSTextView's
        // first-responder caret asks TextKit to lay out the document.
        window.contentView?.layoutSubtreeIfNeeded()
        showWindow(nil); window.makeKeyAndOrderFront(nil)
        EditorTourController.shared.showOnFirstLaunchIfNeeded(for: self)
    }
    override func showWindow(_ sender: Any?) {
        openSearchPresented = true
        super.showWindow(sender)
    }
    var canSearchOpenBuffer: Bool {
        openSearchPresented && !closing && window != nil && window?.attachedSheet == nil
            && !surface.textView.hasMarkedText()
    }
    var canCompareOpenBuffer: Bool { canSearchOpenBuffer && !documentWorking }
    var openBufferIdentity: EditorBufferIdentity { .init(document: openSearchID, generation: surface.generation) }
    var editableBufferIdentity: EditorBufferIdentity? {
        !readOnlyPresentation && canCompareOpenBuffer && surface.textView.isEditable ? openBufferIdentity : nil
    }
    var openEditorReference: EditorOpenSearch.Reference {
        .init(id: openSearchID, generation: surface.generation, name: openSearchName,
              context: openSearchContext, isEdited: window?.isDocumentEdited == true)
    }
    static func openSearchDocuments(preferred: NativeTextEditorWindow? = nil) -> [NativeTextEditorWindow] {
        var seen = Set<UUID>()
        return ((preferred.map { [$0] } ?? []) + (NSApp.orderedWindows + NSApp.windows).compactMap {
            $0.windowController as? NativeTextEditorWindow
        }).filter { $0.canSearchOpenBuffer && seen.insert($0.openSearchID).inserted }
    }
    func captureOpenSearchBuffer() -> EditorOpenSearch.Buffer? {
        guard canSearchOpenBuffer else { return nil }
        return .init(id: openSearchID, generation: surface.generation, name: openSearchName,
            context: openSearchContext, text: surface.textView.string)
    }
    func revealOpenSearchMatch(_ range: NSRange, generation: UUID, returningTo origin: EditorDocumentNavigation.Location?) -> Bool {
        guard canSearchOpenBuffer, surface.generation == generation,
              Range(range, in: surface.textView.string) != nil else { return false }
        let history = EditorDocumentNavigation.shared
        focusNavigationTarget()
        surface.revealNavigationSelection(range, remembersLocation: false)
        if let origin, history.location(in: self) != origin { history.record(origin) }
        return true
    }

    func focusNavigationTarget() {
        guard let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.tabGroup?.selectedWindow = window
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(surface.textView)
    }

    /// Owners call once after accepting an actual terminal Save result. Hidden
    /// completions are consumed, never queued for a later focus/tab change.
    func announceSaveResult(_ result: SaveAnnouncement, attempt: UUID) {
        guard consumedSaveAnnouncement != attempt else { return }
        consumedSaveAnnouncement = attempt
        guard !closing, !readOnlyPresentation, NSWorkspace.shared.isVoiceOverEnabled,
              NSApp.isActive, let window, NSApp.keyWindow === window, window.isKeyWindow,
              window.isVisible, window.isOnActiveSpace, !window.isMiniaturized,
              window.occlusionState.contains(.visible), window.attachedSheet == nil,
              window.tabGroup.map({ $0.selectedWindow === window }) ?? true,
              !surface.isHiddenOrHasHiddenAncestor else { return }
        // AppKit requires the application element for announcement requests.
        // No focus, layout or selection notification accompanies the result.
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested,
            userInfo: [.announcement: result.message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    func update(displayName: String, dirty: Bool, status message: String,
                documentFormat: TextDocumentFormat, canSave: Bool, working: Bool,
                canReload: Bool, needsRecovery: Bool, explanation: String? = nil,
                canReviewVersions: Bool? = nil,
                canSaveTextCopy: Bool = false, hasTextCopyRecovery: Bool = false, canViewTextCopyResults: Bool = false,
                textCopyResults: [EditorTextCopyResult] = [], location: EditorLocationContext? = nil,
                offersDiskComparison: Bool = false) {
        window?.title = displayName + " — Traverse"
        let previousDependencies = yamlDependencyNavigation
        let previouslySupportsTaskfile = supportsTaskfileNavigation
        openSearchName = displayName; openSearchContext = location?.label ?? ""
        isWorkflowFile = location?.isWorkflowFile == true
        if previousDependencies != yamlDependencyNavigation || previouslySupportsTaskfile != supportsTaskfileNavigation {
            navigationChoice?.cancel()
            let go = ownMenu?.item(withTitle: "Go")?.submenu
            updateTaskfileCommands(in: go)
            updateYAMLDependencyCommands(in: go)
        }
        surface.usesNotebookOutline = (displayName as NSString).pathExtension.lowercased() == "ipynb"
        window?.tab.title = displayName
        if let window, window.isDocumentEdited != dirty {
            window.isDocumentEdited = dirty
            onEditedChanged?()
        }
        locationRow.isHidden = location == nil
        locationLabel.stringValue = location?.label ?? ""
        locationLabel.toolTip = location?.detail
        locationIcon.image = location.flatMap { NSImage(systemSymbolName: $0.symbol, accessibilityDescription: nil) }
        if working || lastDocumentStatus != message || commandNotice?.generation != surface.generation
            || commandNotice?.language != selectedSyntaxLanguage {
            commandNotice = nil
        }
        lastDocumentStatus = message
        status.stringValue = commandNotice?.message ?? message
        status.toolTip = status.stringValue
        // An unconfirmed Save needs the same readable contrast as the text;
        // it must not look like routine background status on a glass surface.
        status.textColor = needsRecovery || commandNotice != nil ? .labelColor : .secondaryLabelColor
        banner.textColor = needsRecovery ? .labelColor : .secondaryLabelColor
        let encoding = switch documentFormat.encoding {
        case .utf8: "UTF-8"
        case .utf16LittleEndian: "UTF-16 LE"
        case .utf16BigEndian: "UTF-16 BE"
        case .utf32LittleEndian: "UTF-32 LE"
        case .utf32BigEndian: "UTF-32 BE"
        }
        format.title = encoding + (documentFormat.bom ? " BOM" : "")
            + (documentFormat.lineEnding == .crlf ? " · CRLF" : " · LF")
        format.setAccessibilityValue(format.title)
        format.isEnabled = !readOnlyPresentation && !working && surface.canChooseLineEnding
        format.toolTip = format.isEnabled ? "Change line endings for this draft" : format.title
        indentationButton.isEnabled = !readOnlyPresentation && surface.textView.isEditable && !working
        saveButton.isEnabled = !readOnlyPresentation && canSave
        documentWorking = working
        updateDocumentTools()
        if working { closeContextPopover() }
        saveAsButton.isEnabled = !readOnlyPresentation && !saveAsButton.isHidden && !working && !needsRecovery
        refreshCloudDraftAvailability()
        reloadButton.isEnabled = !readOnlyPresentation && canReload
        let reviewAvailable = canReviewVersions ?? needsRecovery
        recoveryButton.isHidden = !reviewAvailable; recoveryButton.isEnabled = reviewAvailable && !working
        stopButton.isHidden = !working; stopButton.isEnabled = working
        let revealDiskNotice = offersDiskComparison && bannerRow.isHidden && explanation != nil
        banner.stringValue = explanation ?? ""; bannerRow.isHidden = explanation == nil
        diskCompareButton.isHidden = !offersDiskComparison
        diskCompareButton.isEnabled = offersDiskComparison && !working
        if revealDiskNotice { ToolContentMotion.reveal(bannerRow, movesContent: false) }
        textCopyButton.isEnabled = canSaveTextCopy
        textCopyButton.isHidden = !hasTextCopyRecovery
        textCopyResultsButton.isEnabled = canViewTextCopyResults
        copyResults = Array(textCopyResults.prefix(9))
        textCopyResultsButton.isHidden = copyResults.isEmpty
        copyActions.isHidden = !hasTextCopyRecovery && copyResults.isEmpty
        recoveryActions.isHidden = copyActions.isHidden && refusedActions.isHidden
        if readOnlyPresentation {
            for button in [saveButton, saveAsButton, cloudDraftButton, reloadButton, recoveryButton, stopButton,
                           textCopyButton, textCopyResultsButton] {
                button.isHidden = true; button.isEnabled = false
            }
            recoveryActions.isHidden = true
        }
        // NSMenu.update validates that menu's own items, not all children.
        // Keep nested File commands current even before the user opens it.
        for root in ownMenu?.items ?? [] { root.submenu?.update() }
        ownMenu?.update()
    }
    /// Defaults update presentation only. Per-window Wrap/Syntax choices remain
    /// session overrides; the controller decides whether a new default applies.
    func applyEditorPreferences(_ value: EditorPreferences, pointSize: CGFloat,
                                applyWrapping: Bool = true) {
        closeContextPopover()
        if applyWrapping {
            wrapping.state = value.wrapsLines ? .on : .off
        }
        documentViewport?.applyAppearance(value.theme.appearance)
        documentViewport?.preview?.applySourceStyle(palette: value.palette, fontFamily: value.fontFamily)
        surface.applyEditorPreferences(value, pointSize: pointSize, applyWrapping: applyWrapping)
        surface.setShowsMinimap(value.showsMinimap)
        surface.setCustomFontFamily(value.customFontFamily)
        refreshGitDiffGutter(nil)
        documentViewport?.preview?.structure?.updateFindColor(surface.textView.findHighlightColor)
    }

    func displayScrollContext(_ value: NativeTextEditorSurface.ScrollContext?) {
        scrollFoldButton.isHidden = value?.fold == nil
        if let fold = value?.fold, let scope = value?.scopes.last {
            scrollFoldButton.image = NSImage(systemSymbolName: fold.collapsed ? "chevron.right" : "chevron.down", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            let action = (fold.collapsed ? "Unfold " : "Fold ") + scope.title
            scrollFoldButton.toolTip = action
            scrollFoldButton.setAccessibilityLabel(action)
        } else {
            scrollFoldButton.image = nil
            scrollFoldButton.toolTip = nil
            scrollFoldButton.setAccessibilityLabel(nil)
        }
        guard let value, let scope = value.scopes.last else {
            ToolContentMotion.finishCrossfade(in: scrollContextButton)
            scrollContextButton.isHidden = true
            scrollContextButton.title = ""
            scrollContextButton.image = nil
            scrollContextButton.toolTip = nil
            return
        }
        let fullTitle = value.scopes.map(\.title).joined(separator: " › ")
        let compactTitle = value.scopes.suffix(2).map(\.title).joined(separator: " › ")
        let revealing = scrollContextButton.isHidden
        if !revealing, scrollContextButton.title != compactTitle { ToolContentMotion.crossfade(scrollContextButton) }
        scrollContextButton.title = compactTitle
        scrollContextButton.image = NSImage(systemSymbolName: scope.kind.icon, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .medium))
        scrollContextButton.toolTip = "Go to " + fullTitle
            + (value.scopes.count > 1 ? ". Option-click to choose a scope." : "")
        scrollContextButton.setAccessibilityLabel("Go to visible scope, " + fullTitle)
        scrollContextButton.setAccessibilityHelp(value.scopes.count > 1 ? "Choose a parent scope from the Go menu." : nil)
        scrollContextButton.isHidden = false
        if revealing { ToolContentMotion.reveal(scrollContextButton, movesContent: false) }
    }
    func selectLanguage(_ value: TextSyntaxLanguage) {
        closeContextPopover()
        surface.setEditingLanguage(value)
        let index = TextSyntaxLanguage.allCases.firstIndex(of: value) ?? 0
        language.selectItem(at: index)
        updateLanguageCommands()
    }
    func finishClose() {
        closing = true
        closeContextPopover()
        commandFinderStorage?.dismiss(restoringFocus: false)
        openSearchStorage?.dismiss(restoringFocus: false)
        cancelLineNavigation()
        _ = window?.makeFirstResponder(nil)
        // The document owner has already accepted the close and drained its
        // work. It needs the synchronous native didClose acknowledgement before
        // retiring the visible buffer. A second user-close/fade would defer that
        // acknowledgement and incorrectly trigger failed-close recovery.
        if let tool = window as? ToolMotionWindow {
            tool.closeImmediatelyAfterFeatureAcceptance()
        } else if let window {
            let native = window.animationBehavior
            window.animationBehavior = .none; window.close(); window.animationBehavior = native
        }
        acceptedCloseEditable = nil
    }
    /// Called only after the document owner has accepted Close and drained its
    /// work. The actual native close remains synchronous in finishClose().
    func prepareAcceptedClose() async -> Bool {
        guard !closing, acceptedCloseEditable == nil, let window else { return false }
        lineNavigation.cancel()
        acceptedCloseEditable = surface.textView.isEditable
        closing = true; surface.textView.isEditable = false
        closeContextPopover()
        let prepared = await ToolWindowCloseMotion.prepareAcceptedClose(window)
        guard prepared, self.window === window else {
            restoreAcceptedClosePresentation(for: window)
            return false
        }
        return true
    }
    func cancelAcceptedClosePreparation() {
        restoreAcceptedClosePresentation(for: window)
    }
    func restoreAcceptedClosePresentation(for window: NSWindow?) {
        if let window { ToolWindowCloseMotion.cancel(window) }
        if let acceptedCloseEditable { surface.textView.isEditable = acceptedCloseEditable }
        acceptedCloseEditable = nil; closing = false
    }
    /// Document owners join captured-text CPU work before releasing their own
    /// buffers. No file-access lifetime or Save operation belongs to this view.
    func closeComparisonAndDrain() async {
        navigationChoice?.cancel()
        await navigationChoice?.value
        await gitLineReview?.closeAndDrain()
        await openSearchStorage?.closeAndDrain()
        await fileSidebar?.files?.projectSearch?.closeAndDrain()
        gitHistoryRequest?.cancel()
        gitDiffGutterTask?.cancel()
        gitDiffGutterTask = nil
        await gitHistoryRequest?.value
        await gitRevisionEditor?.closeAndDrain()
        await gitRevisionDiff?.closeAndDrain()
        await openEditorComparison?.closeAndDrain()
        for comparison in Array(fileComparisons.values) { await comparison.view.closeAndDrain() }
        for captured in Array(capturedComparisons.values) { await captured.closeAndDrain() }
        guard let held = comparison else { return }
        await held.closeAndDrain()
        if comparison === held { comparison = nil }
    }
    #if DEBUG
    var comparisonForVerification: EditorComparisonWindow? { comparison }
    var unsavedChangePreviewForVerification: EditorUnsavedChangePreview? {
        guard contextPopover?.isShown == true else { return nil }
        return contextPopover?.contentViewController as? EditorUnsavedChangePreview
    }
    var schemaDetailsForVerification: NSView? {
        guard contextPopover?.isShown == true, let details = contextPopover?.contentViewController as? EditorSchemaDetails else { return nil }
        return details.view
    }
    var openEditorComparisonForVerification: EditorComparisonWindow? { openEditorComparison }
    var diskComparisonForVerification: EditorComparisonWindow? { fileComparisons[.disk]?.view }
    var iCloudComparisonForVerification: EditorComparisonWindow? { fileComparisons[.iCloudOriginal]?.view }
    var googleDriveComparisonForVerification: EditorComparisonWindow? { fileComparisons[.googleDriveOriginal]?.view }
    var connectedOriginalComparisonForVerification: EditorComparisonWindow? {
        connectedOriginalComparison.flatMap { fileComparisons[.connectedOriginal($0.provider)]?.view }
    }
    var clipboardComparisonForVerification: EditorComparisonWindow? { capturedComparisons[.clipboard] }
    var replacementComparisonForVerification: EditorComparisonWindow? { capturedComparisons[.replacements] }
    var readClipboardForComparisonVerification: (() -> String?)?
    var navigationPasteboardForVerification: NSPasteboard?
    var gitRevisionDiffForVerification: EditorComparisonWindow? { gitRevisionDiff }
    var gitRevisionEditorForVerification: NativeTextSnapshotController? { gitRevisionEditor }
    var documentViewportForVerification: EditorDocumentViewport? { documentViewport }
    func setJSONSchemaForVerification(_ schema: String?, fileName: String? = nil) {
        jsonSchemaSnapshot = schema.map { .init(text: $0, fileName: fileName) }
    }
    #endif
    /// A failed post-close local retirement reopens the same native surface,
    /// including its actual Undo history, in recovery-only mode.
    func reopenAfterFailedClose() {
        cancelAcceptedClosePreparation()
        retainPresentationDuringClose = false
        showWindow(nil); window?.makeKeyAndOrderFront(nil)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // The accepted visual gate blocks input, but only finishClose may
        // perform the native close after the document owner's final recheck.
        guard acceptedCloseEditable == nil else { return false }
        return closing || shouldClose?() == true
    }
    func windowWillClose(_ notification: Notification) {
        closeContextPopover()
        documentViewport?.finishPreviewTransition()
        fileSidebar?.windowWillClose()
        navigationChoice?.cancel()
        gitHistoryRequest?.cancel()
        gitDiffGutterTask?.cancel()
        gitDiffGutterTask = nil
        gitFileHistory?.window?.close()
        gitRevisionEditor?.window.window?.performClose(nil)
        gitRevisionDiff?.window?.performClose(nil)
        openSearchPresented = false
        commandFinderStorage?.dismiss(restoringFocus: false)
        openSearchStorage?.dismiss(restoringFocus: false)
        cancelLineNavigation()
        if !retainPresentationDuringClose {
            hideDocumentPreview(refresh: false)
            surface.clearPrivatePresentation()
        }
        releaseOwnedMenu()
        didClose?()
    }
    func windowDidBecomeKey(_ notification: Notification) {
        surface.textView.refreshFocusPresentation()
        fileSidebar?.windowDidAppear()
        synchronizeKeyboardBehavior()
        refreshCloudDraftAvailability()
        onActivate?()
        guard !ToolWindowMenuOwnership.owns(self) else { return }
        ownMenu = ToolWindowMenuOwnership.claim(self) { makeMenu(base: $0) }
    }
    func windowDidResignKey(_ notification: Notification) {
        surface.textView.refreshFocusPresentation()
        surface.dismissInlineName()
        surface.dismissArguments()
        surface.lineCommands.inputDidChange(preservingExpansion: true); releaseOwnedMenu()
    }

    func refreshCloudDraftAvailability() {
        cloudDraftButton.isEnabled = !readOnlyPresentation && !cloudDraftButton.isHidden && canPublishCloudCopy
            && (canPublishICloudDraft?() ?? true) && (canSaveDropboxChanges?() ?? true) && (canPublishConnectedDraft?() ?? true)
    }
    func windowWillBeginSheet(_ notification: Notification) {
        surface.textView.refreshFocusPresentation()
        surface.dismissArguments()
        closeContextPopover()
        surface.lineCommands.inputDidChange(preservingExpansion: true)
    }
    func releaseOwnedMenu() {
        ToolWindowMenuOwnership.release(self)
        ownMenu = nil
    }
    func makeMenu(base: NSMenu?) -> NSMenu {
        let menu = NSMenu()
        if let applicationItem = base?.items.first?.copy() as? NSMenuItem { menu.addItem(applicationItem) }
        @discardableResult
        func section(_ title: String, _ entries: [(String, Selector, String, NSEvent.ModifierFlags, AnyObject?)]) -> NSMenu {
            let root = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: title)
            for (label, action, key, modifiers, target) in entries {
                let item = NSMenuItem(title: label, action: action, keyEquivalent: key)
                item.keyEquivalentModifierMask = modifiers; item.target = target; submenu.addItem(item)
            }
            root.submenu = submenu; menu.addItem(root)
            return submenu
        }
        let isGitSnapshot = gitLineReview?.isSnapshot == true
        let file = section("File", isGitSnapshot ? [] : [
            (saveButton.title, #selector(saveDocument(_:)), "s", .command, self),
            (saveAsMenuTitle ?? "Save As…", #selector(saveDocumentAs(_:)), "s", [.command, .shift], self),
            ("Save a Text Copy…", #selector(saveTextCopy(_:)), "", .command, self),
            ("Publish New iCloud Copy…", #selector(publishICloudCopy(_:)), "", .command, self),
            ("Review iCloud Copies…", #selector(reviewICloudCopies(_:)), "", .command, self),
            ("Publish New Google Drive Copy…", #selector(publishGoogleDriveCopy(_:)), "", .command, self),
            (connectedDraftProvider.map { "Publish New \($0.rawValue) Copy…" } ?? "Publish Copy…",
                #selector(publishConnectedDraft(_:)), "", .command, self),
            ("Save Changes to Dropbox…", #selector(saveDropboxChanges(_:)), "", .command, self),
            ("Save to Connected Original…", #selector(saveConnectedOriginal(_:)), "", .command, self),
            ("Review Google Drive Copies…", #selector(reviewGoogleDriveCopies(_:)), "", .command, self),
            ("Copy Results…", #selector(showTextCopyResults(_:)), "", .command, self),
            ("Reload from File…", #selector(reloadDocument(_:)), "", .command, self),
            (recoveryMenuTitle ?? "Review Retained Versions…", #selector(reviewVersions(_:)), "", .command, self)
        ])
        if !readOnlyPresentation && saveAsButton.isHidden,
           let duplicate = file.items.first(where: { $0.action == #selector(saveDocumentAs(_:)) }) {
            file.removeItem(duplicate)
        }
        file.delegate = self
        if !isGitSnapshot && fileSidebar != nil {
            file.insertItem(BrowserMenus.item("Open Project File…", #selector(findProjectFile(_:)), key: "p", target: self), at: 0)
        }
        if !file.items.isEmpty { file.addItem(.separator()) }
        BrowserMenus.addSection("Compare", to: file) { comparisons in
            if !isGitSnapshot && !readOnlyPresentation {
                comparisons.addItem(BrowserMenus.item("Compare Changes…", #selector(compareChanges(_:)), target: self))
                if diskComparisonSource != nil {
                    comparisons.addItem(BrowserMenus.item("Compare with File on Disk…", #selector(compareWithDisk(_:)), target: self))
                }
                if iCloudComparisonSource != nil {
                    let item = BrowserMenus.item("Compare with iCloud Original…", #selector(compareWithICloudOriginal(_:)), target: self)
                    item.toolTip = "Select the original in its checked iCloud folder. macOS may download it for this comparison."
                    comparisons.addItem(item)
                }
                if googleDriveComparisonSource != nil {
                    let item = BrowserMenus.item("Compare with Google Drive Original…", #selector(compareWithGoogleDriveOriginal(_:)), target: self)
                    item.toolTip = "Open the original folder in the connected Google Drive tab to check its latest listed version."
                    comparisons.addItem(item)
                }
                if let connected = connectedOriginalComparison {
                    let item = BrowserMenus.item("Compare with \(connected.provider) Original…",
                        #selector(compareWithConnectedOriginal(_:)), target: self)
                    item.toolTip = "Open the original folder in the connected \(connected.provider) tab to check its latest listed version."
                    comparisons.addItem(item)
                }
            }
            comparisons.addItem(BrowserMenus.item("Compare with Open Editor…", #selector(chooseOpenEditorComparison(_:)), target: self))
            comparisons.addItem(BrowserMenus.item("Compare with Clipboard", #selector(compareWithClipboard(_:)), target: self))
        }
        BrowserMenus.addSection("Git", to: file, identifier: BrowserMenus.gitSectionIdentifier) { git in
            if !isGitSnapshot && fileSidebar != nil {
                git.addItem(BrowserMenus.item("Review Staged Changes…", #selector(reviewCurrentGitStagedChanges(_:)), target: self))
                git.addItem(BrowserMenus.item("Compare Working Folder…", #selector(compareCurrentGitWorkingFolder(_:)), target: self))
                git.addItem(BrowserMenus.item("Stage Saved File…", #selector(stageSavedGitFile(_:)), target: self))
                git.addItem(BrowserMenus.item("Unstage File…", #selector(unstageCurrentGitFile(_:)), target: self))
                git.addItem(.separator())
                git.addItem(BrowserMenus.item("Git File History…", #selector(showCurrentGitHistory(_:)), target: self))
                for (title, intent) in [("Compare Editor with HEAD", EditorGitRevisionIntent.compareHead), ("Compare Editor with Git Index", .compareIndex)] {
                    let item = BrowserMenus.item(title, #selector(compareEditorWithGit(_:)), target: self)
                    item.tag = intent.rawValue
                    git.addItem(item)
                }
                git.addItem(BrowserMenus.item("Open or Compare Git Revision…", #selector(chooseCurrentGitRevision(_:)), target: self))
                git.addItem(BrowserMenus.item("Compare Git Revisions…", #selector(compareCurrentGitRevisions(_:)), target: self))
                git.addItem(BrowserMenus.item("Open or Compare File in Git Worktree…", #selector(chooseCurrentGitWorktree(_:)), target: self))
            }
            if gitLineReview != nil {
                if !git.items.isEmpty { git.addItem(.separator()) }
                git.addItem(BrowserMenus.item("Show Commit for Line…", #selector(showGitLineCommit(_:)), target: self))
                git.addItem(BrowserMenus.item("Stop Git Lookup", #selector(stopGitLineCommit(_:)), target: self))
            }
        }
        menuNeedsUpdate(file)
        file.addItem(.separator())
        file.addItem(BrowserMenus.item("Close", #selector(NSWindow.performClose(_:)), key: "w", target: nil))
        let edit = section("Edit", [
            ("Undo Typing", #selector(NativeTextUndoActions.undo(_:)), "z", .command, nil),
            ("Redo Typing", #selector(NativeTextUndoActions.redo(_:)), "z", [.command, .shift], nil),
            ("Cut", #selector(NSText.cut(_:)), "x", .command, nil),
            ("Copy", #selector(NSText.copy(_:)), "c", .command, nil),
            ("Copy Styled Preview Text", #selector(copyStyledPreviewText(_:)), "", [], self),
            ("Paste", #selector(NSText.paste(_:)), "v", .command, nil),
            ("Select All", #selector(NSText.selectAll(_:)), "a", .command, nil)
        ])
        edit.item(withTitle: "Copy Styled Preview Text")?.isHidden = documentViewport?.preview?.supportsStyledCopy != true
        edit.insertItem(.separator(), at: 2)
        edit.addItem(.separator())
        EditorFindMenu.items(target: self, selector: #selector(performFind(_:)), allowsReplacement: !readOnlyPresentation).forEach(edit.addItem)
        BrowserMenus.addSection("Replacements", to: edit) { replacements in
            guard !readOnlyPresentation else { return }
            replacements.addItem(BrowserMenus.item("Replace Occurrences in File…", #selector(replaceOccurrencesInFile(_:)), target: self))
            replacements.addItem(BrowserMenus.item("Preview Replacements…", #selector(previewFindReplacements(_:)), target: self))
        }
        edit.addItem(BrowserMenus.item("Find in Open Editors…", #selector(findInOpenEditors(_:)), key: "f",
            modifiers: [.command, .shift], target: self))
        BrowserMenus.addSection("Search Scope", to: edit) { scope in
            scope.addItem(EditorFindMenu.selectionItem(target: self, selector: #selector(findInSelection(_:))))
            scope.addItem(BrowserMenus.item("Find in Current Scope…", #selector(findInCurrentScope(_:)), target: self))
            if fileSidebar != nil {
                scope.addItem(BrowserMenus.item("Find in Selected Folder…", #selector(findSelectedFolderText(_:)), target: self))
                scope.addItem(BrowserMenus.item("Find in Project…", #selector(findProjectText(_:)), target: self))
            }
        }
        edit.addItem(.separator())
        BrowserMenus.addSection("Selection", to: edit) { selection in
            selection.addItem(BrowserMenus.item("Select Inside Brackets", #selector(selectInsideBrackets(_:)), target: self))
            if !readOnlyPresentation {
                selection.addItem(BrowserMenus.item("Select Next Occurrence", #selector(selectNextOccurrence(_:)), key: "d",
                    modifiers: .command, target: self))
                selection.addItem(BrowserMenus.item("Select All Occurrences", #selector(selectAllOccurrences(_:)), key: "L",
                    modifiers: [.command, .shift], target: self))
                selection.addItem(BrowserMenus.item("Select All Occurrences (⌃⌘G)", #selector(selectAllOccurrences(_:)), key: "g",
                    modifiers: [.control, .command], target: self))
                selection.addItem(BrowserMenus.item("Remove Last Occurrence", #selector(removeLastOccurrence(_:)), target: self))
                selection.addItem(BrowserMenus.item("Select Matching Names in Scope", #selector(selectCodeNamesInScope(_:)), target: self))
                selection.addItem(BrowserMenus.item("Replace Selected Occurrences…", #selector(replaceSelectedOccurrences(_:)), key: "d",
                    modifiers: [.option, .command], target: self))
            }
            EditorSelectionAdjustment.menuItems(target: self, action: #selector(adjustEditorSelection(_:))).forEach(selection.addItem)
        }
        if !readOnlyPresentation {
            edit.addItem(BrowserMenus.item("Complete Name in This File", #selector(completeLocalName(_:)),
                key: String(UnicodeScalar(NSF5FunctionKey)!), modifiers: [], target: self))
            let arguments = BrowserMenus.item("Fill Call Arguments…", #selector(fillLanguageCallArguments(_:)), target: self)
            updateCallArgumentMenu(arguments)
            edit.addItem(arguments)
            if fileSidebar?.files != nil {
                let completion = BrowserMenus.item("Complete Name from Open Project Files…", #selector(completeProjectName(_:)),
                    key: String(UnicodeScalar(NSF5FunctionKey)!), modifiers: [.option], target: self)
                completion.isHidden = !supportsProjectNameCompletion
                edit.addItem(completion)
            }
        }
        edit.addItem(.separator())
        let lineGroups: [(String, [(Int, String, String, NSEvent.ModifierFlags)])] = [
            ("Lines", [
                (0, "Duplicate Lines Down", "D", [.command, .shift]),
                (0, "Duplicate Lines Down (⇧⌥↓)", String(UnicodeScalar(NSDownArrowFunctionKey)!), [.shift, .option]),
                (22, "Duplicate Lines Up", String(UnicodeScalar(NSUpArrowFunctionKey)!), [.shift, .option]),
                (20, "Insert Line Below", "\r", .command),
                (21, "Insert Line Above", "\r", [.command, .shift]),
                (17, "Delete Lines", "K", [.command, .shift]),
                (18, "Join Lines", "j", [.control]),
                (1, "Move Lines Up", String(UnicodeScalar(NSUpArrowFunctionKey)!), .option),
                (2, "Move Lines Down", String(UnicodeScalar(NSDownArrowFunctionKey)!), .option),
                (3, "Toggle Line Comment", "/", .command),
                (6, "Sort Lines Ascending", "", []),
                (7, "Sort Lines Descending", "", []),
                (19, "Reverse Selected Lines", "", []),
                (16, "Remove Duplicate Lines", "", []),
                (8, "Trim Trailing Whitespace", "", [])
            ]),
            ("JSON", [(4, "Format JSON", "F", [.option, .shift]), (11, "Format JSON Block", "", []), (5, "Compact JSON", "", []),
                      (9, "Indent JSON as Written", "", []), (10, "Repair Missing Delimiter", "", []),
                      (14, "Fix and Format JSON", "", []),
                      (12, "Move JSON Item Up", "", []), (13, "Move JSON Item Down", "", []),
                      (15, "Sort JSON Object Keys", "", [])])
        ]
        for (group, commands) in lineGroups {
            BrowserMenus.addSection(group, to: edit) { submenu in
                for (tag, title, key, modifiers) in commands {
                    let item = BrowserMenus.item(title, #selector(performLineCommand(_:)), key: key, modifiers: modifiers, target: self)
                    item.tag = tag
                    submenu.addItem(item)
                }
                if group == "Lines", !readOnlyPresentation {
                    BrowserMenus.addSection("Transform Case", to: submenu) { cases in
                        for style in TextCaseStyle.allCases {
                            let item = BrowserMenus.item(style.title, #selector(transformSelectedCase(_:)), target: self)
                            item.representedObject = style.rawValue
                            cases.addItem(item)
                        }
                    }
                    submenu.addItem(.separator())
                    submenu.addItem(BrowserMenus.item("Insert Code Snippet…", #selector(insertCodeSnippet(_:)),
                        key: "i", modifiers: [.command, .option], target: self))
                    let docstring = BrowserMenus.item("Insert Python Docstring", #selector(insertPythonDocstring(_:)), target: self)
                    docstring.isHidden = selectedSyntaxLanguage != .python
                    submenu.addItem(docstring)
                    indentationCommands().forEach(submenu.addItem)
                    BrowserMenus.addSection("Line Endings", to: submenu) { endings in
                        lineEndingCommands().forEach(endings.addItem)
                    }
                } else if group == "JSON" {
                    if !readOnlyPresentation {
                        submenu.addItem(BrowserMenus.item("Format JSON and Save", #selector(formatJSONAndSave(_:)), target: self))
                        let rename = BrowserMenus.item("Rename JSON Property…", #selector(renameJSONProperty(_:)), target: self)
                        rename.isHidden = !supportsJSONFormatting
                        submenu.addItem(rename)
                    }
                    submenu.addItem(.separator())
                    let pointer = BrowserMenus.item("Copy JSON Pointer", #selector(performJSONPointer(_:)), target: self)
                    pointer.tag = 1
                    submenu.addItem(pointer)
                    let properties = BrowserMenus.item("Find Matching JSON Properties…", #selector(findMatchingJSONProperties(_:)), target: self)
                    properties.isHidden = !supportsJSONFormatting
                    submenu.addItem(properties)
                    let references = BrowserMenus.item("Find References to JSON Value…", #selector(findJSONPointerReferences(_:)), target: self)
                    updateJSONReferenceCommand(references, following: false)
                    submenu.addItem(references)
                    let syntax = BrowserMenus.item("Check JSON", #selector(checkDocumentSyntax(_:)), target: self)
                    let block = BrowserMenus.item("Check JSON Block", #selector(checkDocumentSyntax(_:)), target: self)
                    block.tag = 3
                    submenu.addItem(syntax)
                    submenu.addItem(block)
                    schemaCommands().forEach(submenu.addItem)
                }
            }
        }
        edit.item(withTitle: "JSON")?.isHidden = !showsJSONMenu
        let checkXML = BrowserMenus.item("Check XML Tags", #selector(checkXMLTags(_:)), target: self)
        checkXML.isHidden = selectedSyntaxLanguage != .xml
        edit.addItem(checkXML)
        let xpath = BrowserMenus.item("Copy Element XPath", #selector(copyElementXPath(_:)), target: self)
        xpath.isHidden = checkXML.isHidden
        edit.addItem(xpath)
        let tomlPath = BrowserMenus.item("Copy TOML Key Path", #selector(copyTOMLKeyPath(_:)), target: self)
        tomlPath.isHidden = selectedSyntaxLanguage != .toml
        edit.addItem(tomlPath)
        let citation = BrowserMenus.item("Copy Citation Key", #selector(copyCitationKey(_:)), target: self)
        citation.isHidden = selectedSyntaxLanguage != .bibtex
        edit.addItem(citation)
        for (title, tag) in [("Check XML Syntax", 4), ("Check Property List", 5)] {
            let item = BrowserMenus.item(title, #selector(checkDocumentSyntax(_:)), target: self)
            item.tag = tag
            item.isHidden = checkXML.isHidden
            edit.addItem(item)
        }
        for check in OutlineSyntaxCheck.allCases {
            let item = BrowserMenus.item(check.presentation.title, #selector(checkDocumentSyntax(_:)), target: self)
            item.tag = check.rawValue
            item.isHidden = selectedSyntaxLanguage != check.presentation.language
            edit.addItem(item)
        }
        let checkJSON5 = BrowserMenus.item("Check JSON5 Syntax", #selector(checkDocumentSyntax(_:)), target: self)
        checkJSON5.tag = Self.json5CheckTag
        checkJSON5.isHidden = selectedSyntaxLanguage != .json5
        edit.addItem(checkJSON5)
        let toolchain = BrowserMenus.item("Check Draft Syntax", #selector(checkDocumentSyntax(_:)), target: self)
        toolchain.tag = EditorToolchainSyntaxCheck.python.rawValue
        updateToolchainMenu(toolchain)
        edit.addItem(toolchain)
        let module = BrowserMenus.item(EditorToolchainSyntaxCheck.javaScriptModule.title,
            #selector(checkAsJavaScriptModule(_:)), target: self)
        module.isHidden = selectedToolchainSyntaxCheck != .javaScript || !supportsJavaScriptModuleCheck
        edit.addItem(module)
        let standard = BrowserMenus.item("Check with Clang Using…", #selector(checkWithClangStandard(_:)), target: self)
        standard.isHidden = !offersClangStandard
        edit.addItem(standard)
        let grammar = BrowserMenus.item("Check with Python Using…", #selector(checkWithPythonGrammar(_:)), target: self)
        grammar.isHidden = selectedToolchainSyntaxCheck != .python
        edit.addItem(grammar)
        let swiftMode = BrowserMenus.item("Check with Swift Using…", #selector(checkWithSwiftLanguageMode(_:)), target: self)
        swiftMode.isHidden = selectedToolchainSyntaxCheck != .swift
        edit.addItem(swiftMode)
        let format = BrowserMenus.item("Format Draft", #selector(formatToolchainDraft(_:)), target: self)
        updateToolchainFormatMenu(format)
        edit.addItem(format)
        let formatSelection = BrowserMenus.item("Format Selection", #selector(formatToolchainSelection(_:)), target: self)
        updateToolchainFormatMenu(formatSelection)
        edit.addItem(formatSelection)
        let delimiter = documentPreviewFormat?.delimiter
        let tableCheck = BrowserMenus.item("Check " + (delimiter?.name ?? "Table"), #selector(checkDocumentSyntax(_:)), target: self)
        tableCheck.tag = 7
        tableCheck.isHidden = delimiter == nil
        edit.addItem(tableCheck)
        if !readOnlyPresentation {
            let sort = BrowserMenus.item("Sort Rows…", #selector(sortDelimitedRows(_:)), target: self)
            sort.isHidden = delimiter == nil
            edit.addItem(sort)
            let moveColumn = BrowserMenus.item("Move Column…", #selector(moveDelimitedColumn(_:)), target: self)
            moveColumn.isHidden = delimiter == nil
            edit.addItem(moveColumn)
            if delimiter != nil {
                BrowserMenus.addSection("Table Rows", to: edit) { rows in
                    for command in EditorDelimitedPreview.RowCommand.allCases {
                        let item = BrowserMenus.item(command.title, #selector(editDelimitedRow(_:)), target: self)
                        item.tag = command.rawValue
                        rows.addItem(item)
                    }
                }
                BrowserMenus.addSection("Table Columns", to: edit) { columns in
                    for command in EditorDelimitedPreview.ColumnCommand.allCases {
                        let item = BrowserMenus.item(command.title, #selector(editDelimitedColumn(_:)), target: self)
                        item.tag = command.rawValue
                        columns.addItem(item)
                    }
                    columns.addItem(BrowserMenus.item("Rename Column Header…", #selector(renameDelimitedHeading(_:)), target: self))
                }
            }
            let rename = BrowserMenus.item("Rename XML Element…", #selector(renameXMLElement(_:)), target: self)
            rename.isHidden = checkXML.isHidden
            edit.addItem(rename)
            let renameAnchor = BrowserMenus.item("Rename YAML Anchor…", #selector(renameYAMLAnchor(_:)), target: self)
            renameAnchor.isHidden = selectedSyntaxLanguage != .yaml
            edit.addItem(renameAnchor)
            let renameKey = BrowserMenus.item("Rename TOML Key…", #selector(renameTOMLKey(_:)), target: self)
            renameKey.isHidden = selectedSyntaxLanguage != .toml
            edit.addItem(renameKey)
            let shiftTimings = BrowserMenus.item("Shift Subtitle Timings…", #selector(shiftSubtitleTimings(_:)), target: self)
            shiftTimings.isHidden = EditorSubtitleSyntax.Format(selectedSyntaxLanguage) == nil
            edit.addItem(shiftTimings)
            let subtitleCopy = BrowserMenus.item("Copy as WebVTT", #selector(copyInOtherSubtitleFormat(_:)), target: self)
            updateSubtitleCopyCommand(subtitleCopy)
            edit.addItem(subtitleCopy)
            let closing = BrowserMenus.item("Insert Missing XML End Tag", #selector(insertMissingXMLClosingTag(_:)), target: self)
            closing.isHidden = checkXML.isHidden
            edit.addItem(closing)
            let toggle = BrowserMenus.item("Toggle Property List Boolean", #selector(togglePropertyListBoolean(_:)), target: self)
            toggle.isHidden = documentPreviewFormat != .propertyList
            edit.addItem(toggle)
        }
        let surround = NSMenuItem(title: "Surround Selection", action: nil, keyEquivalent: "")
        let surroundMenu = NSMenu(title: surround.title)
        for pair in EditorSurroundingPair.allCases {
            let item = NSMenuItem(title: pair.title, action: #selector(surroundSelection(_:)), keyEquivalent: "")
            item.tag = pair.rawValue; item.target = self
            surroundMenu.addItem(item)
        }
        if !readOnlyPresentation {
            for item in markdownInlineItems(shortcuts: true) {
                item.isHidden = selectedSyntaxLanguage != .markdown
                    && !(selectedSyntaxLanguage == .html && item.action == #selector(formatMarkup(_:)) && !item.keyEquivalent.isEmpty)
                surroundMenu.addItem(item)
            }
        }
        surround.submenu = surroundMenu; edit.addItem(surround)
        if !readOnlyPresentation {
            let style = NSMenuItem(title: "Markdown Text Style", action: nil, keyEquivalent: "")
            style.submenu = NSMenu(title: style.title)
            markdownBlockStyleItems().forEach { style.submenu?.addItem($0) }
            style.isHidden = selectedSyntaxLanguage != .markdown
            edit.addItem(style)
            BrowserMenus.addSection("HTML Tags", to: edit) { tags in
                htmlTagItems(shortcuts: true).forEach(tags.addItem)
            }
            edit.item(withTitle: "HTML Tags")?.isHidden = selectedSyntaxLanguage != .html
            let markers = NSMenuItem(title: "Merge Conflict Markers", action: nil, keyEquivalent: "")
            let choices = NSMenu(title: markers.title)
            for direction in [EditorJumpDirection.next, .previous] {
                let item = BrowserMenus.item(direction == .next ? "Next Conflict" : "Previous Conflict",
                    #selector(visitConflictMarker(_:)), target: self)
                item.tag = direction.rawValue
                choices.addItem(item)
            }
            choices.addItem(.separator())
            for resolution in EditorConflictMarkers.Resolution.allCases {
                let item = BrowserMenus.item(resolution.title, #selector(resolveConflictMarker(_:)), target: self)
                item.tag = resolution.rawValue
                choices.addItem(item)
            }
            markers.submenu = choices; edit.addItem(markers)
        }
        let view = section("View", [
            (NativeTextEditorSurface.whitespaceMarksTitle, #selector(toggleWhitespaceMarks(_:)), "", [], self),
            ("Document Statistics…", #selector(showDocumentStatistics(_:)), "", [], self),
            (documentPreviewFormat?.title ?? "Document Preview", #selector(toggleDocumentPreview(_:)), "V", .command, self),
            ("Review Markdown Links…", #selector(reviewMarkdownLinks(_:)), "", [], self),
            ("Review String Catalog…", #selector(reviewStringCatalog(_:)), "", [], self),
            ("Follow Source Scroll", #selector(togglePreviewFollow(_:)), "", [], self)
        ])
        view.items.first { $0.action == #selector(toggleDocumentPreview(_:)) }?.isHidden = documentPreviewFormat == nil
        view.item(withTitle: "Review Markdown Links…")?.isHidden = selectedSyntaxLanguage != .markdown
        view.item(withTitle: "Review String Catalog…")?.isHidden = !supportsStringCatalogReview
        view.items.first { $0.action == #selector(togglePreviewFollow(_:)) }?.isHidden = documentViewport?.preview == nil
        for direction in [EditorJumpDirection.next, .previous] {
            let item = BrowserMenus.item("", #selector(moveEditorFocus(_:)), key: String(UnicodeScalar(NSF6FunctionKey)!),
                modifiers: direction == .previous ? .shift : [], target: self)
            item.tag = direction.rawValue
            view.addItem(item)
        }
        updateEditorFocusItems(in: view, showsPreview: documentViewport?.preview != nil)
        BrowserMenus.addSection("Code Folding", to: view) { folding in
            let commands: [(CodeFoldingCommand, String, String)] = [
                (.fold, "Fold Block", "["), (.unfold, "Unfold Block", "]"),
                (.foldTopLevel, "Fold Top-Level Blocks", ""), (.unfoldAll, "Unfold All Blocks", "")
            ]
            for (command, title, key) in commands {
                let item = BrowserMenus.item(title, #selector(changeCodeFold(_:)), key: key,
                    modifiers: key.isEmpty ? [] : [.command, .option], target: self)
                item.tag = command.rawValue
                folding.addItem(item)
            }
            folding.addItem(BrowserMenus.item("Fold Visible Block", #selector(toggleVisibleScopeFold(_:)), target: self))
        }
        BrowserMenus.addSection("Structure Branches", to: view) { menu in
            for action in EditorStructureOutline.Disclosure.allCases {
                let item = BrowserMenus.item(action.title, #selector(discloseStructureBranches(_:)), target: self)
                item.tag = action.rawValue
                menu.addItem(item)
            }
        }
        view.item(withTitle: "Structure Branches")?.isHidden = documentViewport?.preview?.structure == nil
        if fileSidebar != nil {
            view.addItem(.separator())
            view.addItem(BrowserMenus.item("Editor Sidebar", #selector(toggleEditorSidebar(_:)), key: "\\", target: self))
            view.addItem(.separator())
            let sidebarModes: [(EditorSidebarMode, String, String)] = [
                (.files, "Project Files", ""), (.open, "Open Editors", ""),
                (.outline, "Document Outline", "o"), (.problems, "Problems", "")
            ]
            for (mode, title, key) in sidebarModes {
                let item = BrowserMenus.item(title, #selector(showSidebarMode(_:)), key: key, modifiers: [.command, .shift], target: self)
                item.tag = mode.rawValue
                view.addItem(item)
            }
            view.addItem(BrowserMenus.item("Reveal Current File", #selector(revealCurrentFile(_:)), target: self))
        }
        let fontSubmenu = NSMenu(title: "Monospace Font")
        let sysFontItem = BrowserMenus.item("System Monospace (SF Mono)", #selector(chooseMonospaceFont(_:)), target: self)
        sysFontItem.representedObject = ""
        fontSubmenu.addItem(sysFontItem)
        fontSubmenu.addItem(.separator())
        let installedMono = NSFontManager.shared.availableFontFamilies.filter { family in
            guard let font = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: 13) else { return false }
            return NSFontManager.shared.traits(of: font).contains(.fixedPitchFontMask)
        }.sorted()
        for family in installedMono.prefix(24) {
            let item = BrowserMenus.item(family, #selector(chooseMonospaceFont(_:)), target: self)
            item.representedObject = family
            fontSubmenu.addItem(item)
        }
        let fontParent = NSMenuItem(title: "Monospace Font", action: nil, keyEquivalent: "")
        fontParent.submenu = fontSubmenu
        view.addItem(.separator())
        view.addItem(fontParent)
        let go = section("Go", [
            ("Go to Line…", #selector(showGoToLine(_:)), "l", .command, self),
            ("Go to Line (Ctrl+G)…", #selector(showGoToLine(_:)), "g", .control, self),
            ("Find an Editor Command…", #selector(findEditorCommand(_:)), "p", [.command, .shift], self),
            ("Toggle Wrap Lines", #selector(toggleWrapLinesFromMenu(_:)), "z", .option, self),
            ("Toggle Code Minimap", #selector(toggleMinimapFromMenu(_:)), "m", .option, self),
            ("Refresh Git Diff Gutter", #selector(refreshGitDiffGutter(_:)), "", [], self),
            ("Format XML / TOML / YAML", #selector(formatStructuredDocument(_:)), "f", [.command, .option, .shift], self),
            ("Run File / Quick Console…", #selector(openQuickRunner(_:)), "r", [.command, .shift], self),
            ("Go to Cell…", #selector(goToDelimitedCell(_:)), "", [], self),
            ("Copy Cell Address", #selector(copyDelimitedCellAddress(_:)), "", [], self),
            ("Find Matching Cells…", #selector(findMatchingDelimitedCells(_:)), "", [], self),
            ("Copy Notebook Cell Source", #selector(copyNotebookCellSource(_:)), "", [], self),
            ("Go to JSON Pointer…", #selector(performJSONPointer(_:)), "", [], self),
            ("Follow JSON Pointer in $ref", #selector(followJSONDocumentReference(_:)), "", [], self),
            ("Find References to JSON Value…", #selector(findJSONPointerReferences(_:)), "", [], self),
            ("Go to TOML Key Path…", #selector(goToTOMLKeyPath(_:)), "", [], self),
            ("Go to Referenced Cargo Feature", #selector(findCargoFeature(_:)), "", [], self),
            ("Go to Element XPath…", #selector(goToElementXPath(_:)), "", [], self),
            ("Go to Element ID…", #selector(goToXMLElementID(_:)), "", [], self),
            ("Go to Subtitle Time…", #selector(goToSubtitleTime(_:)), "", [], self),
            ("Next Issue", #selector(goToIssue(_:)), String(UnicodeScalar(NSF8FunctionKey)!), [], self),
            ("Previous Issue", #selector(goToIssue(_:)), String(UnicodeScalar(NSF8FunctionKey)!), .shift, self),
            ("Review Issues…", #selector(openIssues(_:)), "", [], self),
            ("Problems in Open Editors…", #selector(findOpenProblems(_:)), "", [], self),
            ("Go to Matching Bracket", #selector(goToMatchingBracket(_:)), "\\", [.command, .shift], self),
            ("Go to Visible Scope", #selector(goToVisibleScope(_:)), "", [], self),
            ("Choose Visible Scope…", #selector(chooseVisibleScope(_:)), "", [], self),
            ("Find Declaration in This File", #selector(findLocalDeclaration(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [], self),
            ("Go to SQL CTE Declaration", #selector(findSQLCTEDeclaration(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.option], self),
            ("SQL Statements…", #selector(reviewSQLStatements(_:)), "", [], self),
            ("Go to GraphQL Fragment", #selector(findGraphQLFragment(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.option], self),
            ("Go to Protobuf Type", #selector(findProtobufType(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.option], self),
            ("Go to Prisma Type", #selector(findPrismaType(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.option], self),
            ("Go to CMake Definition", #selector(findCMakeDefinition(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.option], self),
            ("Find Name in Code…", #selector(findNameInCode(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.option, .shift], self),
            ("Find Code Name in Open Editors…", #selector(findCodeNameInOpenEditors(_:)), "", [], self),
            ("Find Links to HTML Anchor…", #selector(findHTMLAnchorLinks(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find References to XML ID…", #selector(findXMLElementReferences(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find CSS Custom Property References…", #selector(findCSSCustomPropertyReferences(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find HTTP Variable References…", #selector(findHTTPVariableReferences(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find Environment Variable References…", #selector(findDotEnvVariableReferences(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find Protobuf Type References…", #selector(findProtobufTypeReferences(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find Prisma Type References…", #selector(findPrismaTypeReferences(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find GraphQL Fragment Spreads…", #selector(findGraphQLFragmentSpreads(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find CMake References…", #selector(findCMakeReferences(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find Makefile Dependents…", #selector(findMakefileDependents(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find Ninja Rule Uses…", #selector(findNinjaRuleUses(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find nginx Upstream References…", #selector(findNginxUpstreamReferences(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find Docker Stage References…", #selector(findDockerStageReferences(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Show Call Parameters…", #selector(showCallParameters(_:)), " ", [.control, .shift], self),
            ("Find YAML Aliases…", #selector(findYAMLAliases(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Review YAML Anchors…", #selector(reviewYAMLAnchors(_:)), "", [], self),
            ("Review systemd Relationships…", #selector(reviewSystemdRelationships(_:)), "", [], self),
            ("Go to Task Definition", #selector(findTaskfileDefinition(_:)), "", [], self),
            ("Find Task Calls…", #selector(findTaskfileCalls(_:)), "", [], self),
            ("Review Taskfile Tasks…", #selector(reviewTaskfileTasks(_:)), "", [], self),
            ("Go to Workflow Job", #selector(findYAMLDependency(_:)), "", [], self),
            ("Find Dependent Jobs…", #selector(findYAMLDependents(_:)), "", [], self),
            ("Go to Symbol in This File…", #selector(goToDocumentSymbol(_:)), "o", [.command, .control], self),
            ("Jump to Import…", #selector(goToDocumentImport(_:)), "", [], self),
            ("Go to Symbol in Open Editors…", #selector(goToOpenSymbol(_:)), "o", [.command, .option], self)
        ])
        go.item(withTitle: "Next Issue")?.tag = EditorJumpDirection.next.rawValue
        go.item(withTitle: "Previous Issue")?.tag = EditorJumpDirection.previous.rawValue
        go.item(withTitle: "Go to Cell…")?.isHidden = documentPreviewFormat?.delimiter == nil
        go.item(withTitle: "Copy Cell Address")?.isHidden = documentPreviewFormat?.delimiter == nil
        go.item(withTitle: "Copy Notebook Cell Source")?.isHidden = documentPreviewFormat != .notebook
        go.item(withTitle: "Go to Subtitle Time…")?.isHidden = EditorSubtitleSyntax.Format(selectedSyntaxLanguage) == nil
        go.item(withTitle: "Find Name in Code…")?.isHidden = selectedSyntaxLanguage.map(EditorCodeNameSearch.supports) != true
        go.item(withTitle: "Find Links to HTML Anchor…")?.isHidden = selectedSyntaxLanguage != .html
        go.item(withTitle: "Find CSS Custom Property References…")?.isHidden = selectedSyntaxLanguage?.isStylesheet != true
        go.item(withTitle: "Find HTTP Variable References…")?.isHidden = selectedSyntaxLanguage != .httpRequest
        go.item(withTitle: "Find Environment Variable References…")?.isHidden = selectedSyntaxLanguage != .dotenv
        go.item(withTitle: "Go to Protobuf Type")?.isHidden = selectedSyntaxLanguage != .protobuf
        go.item(withTitle: "Find Protobuf Type References…")?.isHidden = selectedSyntaxLanguage != .protobuf
        go.item(withTitle: "Go to Prisma Type")?.isHidden = selectedSyntaxLanguage != .prisma
        go.item(withTitle: "Find Prisma Type References…")?.isHidden = selectedSyntaxLanguage != .prisma
        go.item(withTitle: "Go to SQL CTE Declaration")?.isHidden = selectedSyntaxLanguage != .sql
        go.item(withTitle: "SQL Statements…")?.isHidden = selectedSyntaxLanguage != .sql
        go.item(withTitle: "Go to GraphQL Fragment")?.isHidden = selectedSyntaxLanguage != .graphql
        go.item(withTitle: "Find GraphQL Fragment Spreads…")?.isHidden = selectedSyntaxLanguage != .graphql
        go.item(withTitle: "Find CMake References…")?.isHidden = selectedSyntaxLanguage != .cmake
        go.item(withTitle: "Go to CMake Definition")?.isHidden = selectedSyntaxLanguage != .cmake
        go.item(withTitle: "Go to Referenced Cargo Feature")?.isHidden = !supportsCargoFeatures
        go.item(withTitle: "Find Makefile Dependents…")?.isHidden = selectedSyntaxLanguage != .makefile
        go.item(withTitle: "Find Ninja Rule Uses…")?.isHidden = selectedSyntaxLanguage != .ninja
        go.item(withTitle: "Find nginx Upstream References…")?.isHidden = selectedSyntaxLanguage != .nginx
        go.item(withTitle: "Jump to Import…")?.isHidden = importExtractionLanguage == nil
        go.item(withTitle: "Find Docker Stage References…")?.isHidden = selectedSyntaxLanguage != .dockerfile
        go.item(withTitle: "Show Call Parameters…")?.isHidden = selectedSyntaxLanguage.map(EditorCallParameterQuery.supports) != true
        go.item(withTitle: "Find YAML Aliases…")?.isHidden = selectedSyntaxLanguage != .yaml
        go.item(withTitle: "Review YAML Anchors…")?.isHidden = selectedSyntaxLanguage != .yaml
        go.item(withTitle: "Review systemd Relationships…")?.isHidden = selectedSyntaxLanguage != .systemdUnit
        updateTaskfileCommands(in: go)
        updateYAMLDependencyCommands(in: go)
        BrowserMenus.addSection("Outline", to: go) { menu in
            for direction in EditorJumpDirection.allCases {
                let previous = direction == .previous
                let arrow = String(UnicodeScalar(previous ? NSUpArrowFunctionKey : NSDownArrowFunctionKey)!)
                let item = BrowserMenus.item(previous ? "Previous Outline Item" : "Next Outline Item",
                    #selector(visitOutlineItem(_:)), key: arrow, modifiers: [.command, .option], target: self)
                item.tag = direction.rawValue
                menu.addItem(item)
            }
            menu.addItem(BrowserMenus.item("Go to Enclosing Scope", #selector(goToEnclosingScope(_:)), target: self))
            menu.addItem(BrowserMenus.item("Go to Task Comment…", #selector(goToTaskComment(_:)), target: self))
            menu.addItem(BrowserMenus.item("Task Comments in Open Editors…", #selector(findOpenTaskComments(_:)), target: self))
        }
        if !readOnlyPresentation {
            go.insertItem(BrowserMenus.item("Go to Last Edit", #selector(goToLastEdit(_:)), target: self), at: 1)
            BrowserMenus.addSection("Line Bookmarks", to: go) { menu in
                menu.addItem(BrowserMenus.item("Toggle Line Bookmark", #selector(toggleLineBookmark(_:)), target: self))
                menu.addItem(BrowserMenus.item("Choose Line Bookmark…", #selector(chooseLineBookmark(_:)), target: self))
                let key = String(UnicodeScalar(NSF2FunctionKey)!)
                for direction in [EditorJumpDirection.next, .previous] {
                    let title = direction == .next ? "Next Bookmark" : "Previous Bookmark"
                    let item = BrowserMenus.item(title, #selector(visitLineBookmark(_:)), key: key,
                        modifiers: direction == .next ? [] : [.shift], target: self)
                    item.tag = direction.rawValue
                    menu.addItem(item)
                }
            }
        }
        if fileSidebar != nil {
            go.addItem(BrowserMenus.item("Find Project Declarations…", #selector(findProjectDeclarations(_:)), target: self))
        }
        let showInPreview = BrowserMenus.item("Show in Preview", #selector(revealSourceInPreview(_:)), target: self)
        let goToSource = BrowserMenus.item("Go to Source", #selector(goToPreviewSource(_:)), target: self)
        showInPreview.isHidden = documentViewport?.preview == nil
        goToSource.isHidden = showInPreview.isHidden
        go.addItem(showInPreview)
        go.addItem(goToSource)
        go.addItem(.separator())
        EditorJumpDirection.menuItems(target: self, action: #selector(visitTextLocation(_:))).forEach(go.addItem)
        if !readOnlyPresentation {
            EditorJumpDirection.changeMenuItems(target: self, action: #selector(visitUnsavedChange(_:)), qualifier: "Unsaved ")
                .forEach(go.addItem)
            go.addItem(BrowserMenus.item("Review Unsaved Change…", #selector(reviewSelectedUnsavedLine(_:)),
                key: String(UnicodeScalar(NSF7FunctionKey)!), modifiers: .option, target: self))
            go.addItem(BrowserMenus.item("Go to Unsaved Change…", #selector(chooseUnsavedChange(_:)),
                key: String(UnicodeScalar(NSF7FunctionKey)!), modifiers: [.command, .option], target: self))
        }
        if let window {
            let item = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
            item.submenu = NativeWindowMenu.make(tabbedWindow: window)
            menu.addItem(item)
        }
        if let help = base?.items.last, help.title == "Help", let copy = help.copy() as? NSMenuItem {
            // Help must discover the key editor's own commands rather than
            // forwarding into the browser beneath it.
            for item in copy.submenu?.items ?? [] where item.action == #selector(BrowserViewController.findCommand(_:)) {
                item.action = #selector(findEditorCommand(_:)); item.target = self
            }
            if let submenu = copy.submenu {
                let tourItem = NSMenuItem(title: "Show Editor Tour…", action: #selector(showEditorTour(_:)), keyEquivalent: "")
                tourItem.target = self
                if let tourIndex = submenu.items.firstIndex(where: { $0.title.localizedCaseInsensitiveContains("Show Me Around") }) {
                    submenu.insertItem(tourItem, at: tourIndex + 1)
                } else {
                    submenu.insertItem(tourItem, at: 0)
                }
            }
            menu.addItem(copy)
        }
        if usesControlAliases {
            let basic: Set<String> = [saveButton.title, saveAsMenuTitle ?? "Save As…", "Close", "Undo Typing", "Redo Typing", "Cut", "Copy", "Paste", "Select All", "Find…", "Find in Open Editors…", "Toggle Line Comment"]
            func addAliases(to section: NSMenu) {
                for item in section.items {
                    if let submenu = item.submenu { addAliases(to: submenu) }
                    guard basic.contains(item.title), item.keyEquivalentModifierMask.contains(.command),
                          let alias = item.copy() as? NSMenuItem else { continue }
                    alias.keyEquivalentModifierMask.remove(.command); alias.keyEquivalentModifierMask.insert(.control)
                    alias.isHidden = true; alias.allowsKeyEquivalentWhenHidden = true
                    section.addItem(alias)
                    if item.title == "Redo Typing", let redo = alias.copy() as? NSMenuItem {
                        redo.keyEquivalent = "y"; redo.keyEquivalentModifierMask = .control; section.addItem(redo)
                    }
                }
            }
            for parent in menu.items where ["File", "Edit"].contains(parent.title) {
                guard let submenu = parent.submenu else { continue }
                addAliases(to: submenu)
                if parent.title == "Edit", !readOnlyPresentation {
                    let replace = NSMenuItem(title: "Replace…", action: #selector(performFind(_:)), keyEquivalent: "h")
                    replace.keyEquivalentModifierMask = .control; replace.tag = NSTextFinder.Action.showReplaceInterface.rawValue
                    replace.target = self; replace.isHidden = true; replace.allowsKeyEquivalentWhenHidden = true
                    submenu.addItem(replace)
                }
            }
        }
        return menu
    }

}
