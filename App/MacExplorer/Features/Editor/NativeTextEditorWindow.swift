import AppKit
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
    private enum CodeFoldingCommand: Int {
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
    private let status = NSTextField(labelWithString: "Ready")
    private let position = BrowserKeyboardButton(frame: .zero)
    private let format = BrowserKeyboardButton(frame: .zero)
    private let indentationButton = BrowserKeyboardButton(frame: .zero)
    private let issuesButton = NSButton()
    private let schemaButton = NSButton(title: "Schema", target: nil, action: nil)
    private let repairIssueButton = NSButton(title: "Fix", target: nil, action: nil)
    private let diagnosticActions = NSStackView()
    private let documentTools = NSStackView()
    private let formatDocumentButton = NSButton(title: "Format", target: nil, action: nil)
    private let checkDocumentButton = NSButton(title: "Check", target: nil, action: nil)
    private let sortRowsButton = NSButton(title: "Sort…", target: nil, action: nil)
    private let markdownFormatting = NSStackView()
    private let markdownStylePicker = NSPopUpButton(frame: .zero, pullsDown: true)
    private let markdownLinkButton = NSButton(frame: .zero)
    private let htmlTagPicker = NSPopUpButton(frame: .zero, pullsDown: true)
    private let documentPreviewButton = NSButton(frame: .zero)
    private var documentViewport: EditorDocumentViewport?
    private var previewFollowsSource = false
    private let banner = NSTextField(wrappingLabelWithString: "")
    private let bannerRow = NSStackView()
    private let diskCompareButton = NSButton(title: "Compare with Disk", target: nil, action: nil)
    private let locationRow = NSStackView()
    private let locationIcon = NSImageView()
    private let locationLabel = NSTextField(labelWithString: "")
    let scrollContextButton = NSButton()
    let scrollFoldButton = NSButton()
    private let recoveryActions = NSStackView()
    private let refusedActions = NSStackView()
    private let copyActions = NSStackView()
    private let commandBar = NSStackView()
    private var closing = false
    private var acceptedCloseEditable: Bool?
    private var hasPresentedEditor = false
    let openSearchID = UUID()
    private var openSearchPresented = false
    private var openSearchName: String
    private var openSearchContext = ""
    private var openSearchStorage: EditorOpenSearch?
    var openSearch: EditorOpenSearch {
        if let openSearchStorage { return openSearchStorage }
        let search = EditorOpenSearch(owner: self); openSearchStorage = search
        return search
    }
    var retainPresentationDuringClose = false
    private var ownMenu: NSMenu?
    private var keyboardObservation: AnyCancellable?
    private var textSizeObservation: AnyCancellable?
    private weak var keyboardSettings: BrowserSettings?
    private var usesControlAliases = false
    private let lineNavigation = EditorLineNavigation()
    private var navigationChoice: Task<Void, Never>?
    #if DEBUG
    var projectIndentationFolderForVerification: URL?
    #endif
    private var jsonSchemaSnapshot: EditorJSONSchemaSnapshot? {
        get { surface.selectedJSONSchema }
        set {
            if newValue?.id != jsonSchemaSnapshot?.id, contextPopover?.contentViewController is EditorSchemaDetails {
                closeContextPopover()
            }
            surface.selectJSONSchema(newValue)
            updateSchemaButton()
        }
    }
    private var comparison: EditorComparisonWindow?
    private var openEditorComparison: EditorComparisonWindow?
    private enum FileComparisonKind: Hashable { case disk, iCloudOriginal, googleDriveOriginal, connectedOriginal(String) }
    private var fileComparisons: [FileComparisonKind: (source: EditorFileComparisonSource, view: EditorComparisonWindow)] = [:]
    private enum CapturedComparison { case clipboard, replacements }
    private var capturedComparisons: [CapturedComparison: EditorComparisonWindow] = [:]
    private var contextPopover: NSPopover?
    private var documentWorking = true
    private var lastDocumentStatus = ""
    private var commandNotice: (message: String, generation: UUID, language: TextSyntaxLanguage?)?
    var captureComparison: (@MainActor () -> EditorComparisonCapture?)?
    var diskComparisonSource: (() -> EditorFileComparisonSource?)?
    var iCloudComparisonSource: (() -> EditorFileComparisonSource?)?
    var googleDriveComparisonSource: (() -> EditorFileComparisonSource?)?
    var connectedOriginalComparison: (provider: String, source: () -> EditorFileComparisonSource?)?
    var readReferencedJSONSchema: (@MainActor @Sendable (String, Bool) async throws -> LocalJSONCheck.ReferencedSchemaRead)?
    private var commandFinderStorage: EditorCommandFinder?
    var commandFinder: EditorCommandFinder {
        if let commandFinderStorage { return commandFinderStorage }
        let finder = EditorCommandFinder(owner: self); commandFinderStorage = finder
        return finder
    }
    private var copyResults: [EditorTextCopyResult] = []
    private var readOnlyPresentation = false
    private var consumedSaveAnnouncement: UUID?
    private(set) var fileSidebar: EditorSidebarPresentation?
    var gitLineReview: GitLineReview?
    private var gitFileHistory: GitFileHistoryWindow?
    private var gitHistoryRequest: Task<Void, Never>?
    private var gitRevisionEditor: NativeTextSnapshotController?
    private var gitRevisionDiff: EditorComparisonWindow?
    var onEditedChanged: (() -> Void)?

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
    var onSaveConnectedOriginal: (() -> Void)?
    var canSaveConnectedOriginal: (() -> Bool)?
    var onPublishConnectedDraft: (() -> Void)?
    var canPublishConnectedDraft: (() -> Bool)?
    private var connectedDraftProvider: EditorConnectedDraftProvider?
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
                position.title = "\(selection.ranges.count.formatted()) occurrences selected"
            } else {
                position.title = value.map { "Ln \($0.line), Col \($0.column)" } ?? "Updating position…"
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

    private var canNavigateEditorAreas: Bool {
        !closing && navigationChoice == nil && window?.isKeyWindow == true && window?.attachedSheet == nil
            && !surface.textView.hasMarkedText() && (window?.firstResponder as? NSTextView)?.hasMarkedText() != true
    }

    @objc private func moveEditorFocus(_ sender: NSMenuItem) {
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

    @objc private func showSidebarMode(_ item: NSMenuItem) {
        guard !closing, window?.isKeyWindow == true, let mode = EditorSidebarMode(rawValue: item.tag) else { return }
        fileSidebar?.showMode(mode)
    }

    @objc private func revealCurrentFile(_ sender: Any?) {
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

    @objc private func reviewCurrentGitStagedChanges(_ sender: Any?) { showCurrentGitFolderReview(.index) }
    @objc private func compareCurrentGitWorkingFolder(_ sender: Any?) { showCurrentGitFolderReview(.working) }
    @objc private func stageSavedGitFile(_ sender: Any?) {
        if canEditGitIndex { fileSidebar?.files?.onGitIndexAction?(.stageSavedFile) }
    }
    @objc private func unstageCurrentGitFile(_ sender: Any?) {
        if canEditGitIndex { fileSidebar?.files?.onGitIndexAction?(.unstage) }
    }

    private var canEditGitIndex: Bool {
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

    private func showCurrentGitFolderReview(_ mode: GitComparisonModel.Mode) {
        guard !closing, window?.isKeyWindow == true, let files = fileSidebar?.files,
              let url = files.currentHistoryFile else { return }
        files.onFolderReview?(url, mode)
    }

    @objc func chooseCurrentGitRevision(_ sender: Any?) {
        showGitRevisionChoices(.openOrCompare)
    }

    @objc private func compareCurrentGitRevisions(_ sender: Any?) {
        showGitRevisionChoices(.comparePair)
    }

    @objc private func compareEditorWithGit(_ sender: NSMenuItem) {
        guard let intent = EditorGitRevisionIntent(rawValue: sender.tag), intent == .compareHead || intent == .compareIndex else { return }
        showGitRevisionChoices(intent)
    }

    @objc private func chooseCurrentGitWorktree(_ sender: Any?) {
        guard !closing, window?.isKeyWindow == true, let files = fileSidebar?.files, let url = files.currentHistoryFile else { return }
        files.onWorktree?(url)
    }

    private func showGitRevisionChoices(_ intent: EditorGitRevisionIntent) {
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

    private func presentGitRevisionDiff(parent: NSWindow, settings: BrowserSettings, labels: EditorComparisonWindow.Labels,
                                        capture: @escaping @MainActor () async throws -> EditorComparisonCapture) async {
        await gitRevisionDiff?.closeAndDrain()
        guard !Task.isCancelled, !closing, parent.isVisible else { return }
        let view = EditorComparisonWindow(relativeTo: parent, settings: settings,
            pointSize: surface.textView.font?.pointSize ?? 13, labels: labels, capture: capture)
        gitRevisionDiff = view
        view.didClose = { [weak self, weak view] in if self?.gitRevisionDiff === view { self?.gitRevisionDiff = nil } }
        view.present()
    }

    private func requestGitReview(for url: URL, fileSystem: LocalFileSystem, access: FolderAccessController,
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

    func configureConnectedDraft(_ provider: EditorConnectedDraftProvider, folderName: String) {
        connectedDraftProvider = provider
        let name = provider.rawValue
        cloudDraftButton.isHidden = false
        cloudDraftButton.title = "Publish to \(name)…"
        cloudDraftButton.action = #selector(publishConnectedDraft(_:))
        cloudDraftButton.setAccessibilityIdentifier("editor-publish-\(name.lowercased())-draft")
        cloudDraftButton.setAccessibilityLabel("Publish New \(name) Copy")
        cloudDraftButton.toolTip = "Publish a new copy to \(folderName) in \(name). Save keeps your local draft up to date."
    }

    /// Immutable current-server snapshots have no writing or export handlers.
    /// Keep the native Find, selection, syntax and line-navigation surface.
    func configureReadOnlyPresentation() {
        readOnlyPresentation = true
        surface.textView.isEditable = false
        indentationButton.isHidden = true
        format.image = nil
        updateIssueRepair()
        commandBar.isHidden = true
        for button in [saveButton, saveAsButton, cloudDraftButton, reloadButton, recoveryButton, stopButton,
                       textCopyButton, textCopyResultsButton] {
            button.isHidden = true; button.isEnabled = false
        }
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
    private func synchronizeKeyboardBehavior() {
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
        openSearchName = displayName; openSearchContext = location?.label ?? ""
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
        cloudDraftButton.isEnabled = !readOnlyPresentation && !cloudDraftButton.isHidden && canPublishCloudCopy
            && (canPublishICloudDraft?() ?? true) && (canSaveDropboxChanges?() ?? true) && (canPublishConnectedDraft?() ?? true)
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
        documentViewport?.preview?.structure?.updateFindColor(surface.textView.findHighlightColor)
    }

    private func displayScrollContext(_ value: NativeTextEditorSurface.ScrollContext?) {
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
    private func restoreAcceptedClosePresentation(for window: NSWindow?) {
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
    func windowWillBeginSheet(_ notification: Notification) {
        surface.textView.refreshFocusPresentation()
        surface.dismissArguments()
        closeContextPopover()
        surface.lineCommands.inputDidChange(preservingExpansion: true)
    }
    private func releaseOwnedMenu() {
        ToolWindowMenuOwnership.release(self)
        ownMenu = nil
    }
    private func makeMenu(base: NSMenu?) -> NSMenu {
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
                (0, "Duplicate Lines", "D", [.command, .shift]),
                (1, "Move Lines Up", String(UnicodeScalar(NSUpArrowFunctionKey)!), .option),
                (2, "Move Lines Down", String(UnicodeScalar(NSDownArrowFunctionKey)!), .option),
                (3, "Toggle Line Comment", "/", .command),
                (6, "Sort Lines Ascending", "", []),
                (7, "Sort Lines Descending", "", []),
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
        let go = section("Go", [
            ("Go to Line…", #selector(showGoToLine(_:)), "g", .control, self),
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
            ("Go to CMake Command Definition", #selector(findCMakeCommandDefinition(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.option], self),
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
            ("Find CMake Command Calls…", #selector(findCMakeCommandCalls(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find Makefile Dependents…", #selector(findMakefileDependents(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Find Docker Stage References…", #selector(findDockerStageReferences(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Show Call Parameters…", #selector(showCallParameters(_:)), " ", [.control, .shift], self),
            ("Find YAML Aliases…", #selector(findYAMLAliases(_:)), String(UnicodeScalar(NSF12FunctionKey)!), [.shift], self),
            ("Review YAML Anchors…", #selector(reviewYAMLAnchors(_:)), "", [], self),
            ("Review systemd Relationships…", #selector(reviewSystemdRelationships(_:)), "", [], self),
            ("Go to Task Definition", #selector(findTaskfileDefinition(_:)), "", [], self),
            ("Find Task Calls…", #selector(findTaskfileCalls(_:)), "", [], self),
            ("Review Taskfile Tasks…", #selector(reviewTaskfileTasks(_:)), "", [], self),
            ("Go to Symbol in This File…", #selector(goToDocumentSymbol(_:)), "o", [.command, .control], self),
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
        go.item(withTitle: "Find CMake Command Calls…")?.isHidden = selectedSyntaxLanguage != .cmake
        go.item(withTitle: "Go to CMake Command Definition")?.isHidden = selectedSyntaxLanguage != .cmake
        go.item(withTitle: "Go to Referenced Cargo Feature")?.isHidden = !supportsCargoFeatures
        go.item(withTitle: "Find Makefile Dependents…")?.isHidden = selectedSyntaxLanguage != .makefile
        go.item(withTitle: "Find Docker Stage References…")?.isHidden = selectedSyntaxLanguage != .dockerfile
        go.item(withTitle: "Show Call Parameters…")?.isHidden = selectedSyntaxLanguage.map(EditorCallParameterQuery.supports) != true
        go.item(withTitle: "Find YAML Aliases…")?.isHidden = selectedSyntaxLanguage != .yaml
        go.item(withTitle: "Review YAML Anchors…")?.isHidden = selectedSyntaxLanguage != .yaml
        go.item(withTitle: "Review systemd Relationships…")?.isHidden = selectedSyntaxLanguage != .systemdUnit
        updateTaskfileCommands(in: go)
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
            return canUseJSONPointer || canUseJSONRecordPointer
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
        case #selector(findCMakeCommandDefinition(_:)), #selector(findCMakeCommandCalls(_:)):
            return selectedSyntaxLanguage == .cmake && canFollowDraftReference
        case #selector(findCargoFeature(_:)):
            return supportsCargoFeatures && canFollowDraftReference
        case #selector(findMakefileDependents(_:)):
            return selectedSyntaxLanguage == .makefile && canFollowDraftReference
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
                if let provider = connectedOriginalSaveProvider { menu.title = "Save to \(provider) Original…" }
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
        case #selector(findInOpenEditors(_:)), #selector(goToOpenSymbol(_:)), #selector(findOpenTaskComments(_:)),
             #selector(findOpenProblems(_:)), #selector(findCodeNameInOpenEditors(_:)):
            return canDiscoverCommands && canSearchOpenBuffer
        case #selector(goToDocumentSymbol(_:)):
            return canDiscoverCommands && canSearchOpenBuffer && surface.currentOutlineForSymbols?.value.entries.isEmpty == false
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
        case #selector(selectNextOccurrence(_:)):
            return !closing && !documentWorking && !readOnlyPresentation && surface.canSelectNextOccurrence
        case #selector(selectCodeNamesInScope(_:)):
            return !documentWorking && !readOnlyPresentation && canChooseNavigationTarget && surface.lineCommands.canSelectCodeNames
        case #selector(replaceSelectedOccurrences(_:)):
            return !documentWorking && !readOnlyPresentation && canChooseNavigationTarget
                && surface.textView.isEditable && !surface.textView.hasMarkedText() && surface.occurrenceSelection != nil
        case #selector(previewFindReplacements(_:)): return focusedDocumentPreview == nil && surface.find.canPreviewReplacements
        case #selector(performLineCommand(_:)):
            if item.tag == 16 {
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
    private var canCompare: Bool {
        !closing && !readOnlyPresentation && !documentWorking && captureComparison != nil && window?.isVisible == true
            && window?.attachedSheet == nil && !surface.textView.hasMarkedText()
    }
    @objc func compareChanges(_ sender: Any?) {
        guard window?.isKeyWindow == true else { return }
        savedComparison()?.present()
    }
    private func savedComparison() -> EditorComparisonWindow? {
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
    @objc private func toggleWhitespaceMarks(_ sender: Any?) {
        guard window?.isKeyWindow == true, window?.attachedSheet == nil, !surface.textView.hasMarkedText() else { return }
        surface.setWhitespaceMarks(!surface.showsWhitespaceMarks)
    }

    @objc func chooseOpenEditorComparison(_ sender: Any?) {
        guard window?.isKeyWindow == true, canCompareOpenBuffer else { return }
        if let openEditorComparison, !openEditorComparison.closed { openEditorComparison.present(); return }
        openSearch.present(.compare)
    }
    @objc private func compareWithDisk(_ sender: Any?) { presentFileComparison(.disk) }
    @objc private func compareWithICloudOriginal(_ sender: Any?) { presentFileComparison(.iCloudOriginal) }
    @objc private func compareWithGoogleDriveOriginal(_ sender: Any?) { presentFileComparison(.googleDriveOriginal) }
    @objc private func compareWithConnectedOriginal(_ sender: Any?) {
        if let connected = connectedOriginalComparison { presentFileComparison(.connectedOriginal(connected.provider)) }
    }

    private func presentFileComparison(_ kind: FileComparisonKind) {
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
    private func comparisonSide() -> EditorComparisonCapture.Side {
        .init(text: surface.textView.string, format: surface.documentFormat, language: selectedSyntaxLanguage ?? .plain,
            editor: editableBufferIdentity)
    }

    private var canCompareClipboard: Bool {
        canCompareOpenBuffer && surface.textView.selectedRanges.count == 1
            && capturedComparisons[.clipboard]?.canPresentCapture != false
    }

    @objc private func compareWithClipboard(_ sender: Any?) {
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

    private func showReplacementPreview(_ plan: EditorFindReplacement) -> Bool {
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

    private func clipboardTextForComparison() -> String? {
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
    @objc func findInOpenEditors(_ sender: Any?) { if !closing { openSearch.present() } }
    @objc private func findCodeNameInOpenEditors(_ sender: Any?) { if !closing { openSearch.present(.codeNames) } }
    @objc private func goToOpenSymbol(_ sender: Any?) { if !closing { openSearch.present(.symbols) } }
    @objc private func findOpenTaskComments(_ sender: NSMenuItem) {
        if validateUserInterfaceItem(sender) { openSearch.present(.tasks) }
    }
    @objc private func findOpenProblems(_ sender: NSMenuItem) {
        if validateUserInterfaceItem(sender) { openSearch.present(.problems) }
    }
    @objc private func goToDocumentSymbol(_ sender: Any?) {
        guard !closing, surface.currentOutlineForSymbols?.value.entries.isEmpty == false else { return }
        openSearch.present(.documentSymbols)
    }
    @objc private func findProjectFile(_ sender: Any?) {
        guard !closing else { return }
        fileSidebar?.files?.findProjectFile(in: self)
    }
    @objc private func findProjectText(_ sender: Any?) {
        guard !closing else { return }
        fileSidebar?.files?.findProjectFile(in: self, purpose: .findText)
    }
    @objc private func findProjectDeclarations(_ sender: Any?) {
        guard !closing else { return }
        fileSidebar?.files?.findProjectFile(in: self, purpose: .findDeclarations)
    }
    @objc func findSelectedFolderText(_ sender: Any?) {
        guard !closing, fileSidebar?.isShown == true else { return }
        fileSidebar?.files?.findProjectFile(in: self, purpose: .findFolderText)
    }
    @objc private func surroundSelection(_ sender: NSMenuItem) {
        guard !closing, surface.lineCommands.canPerform, surface.textView.selectedRange().length > 0,
              let pair = EditorSurroundingPair(rawValue: sender.tag) else { return }
        surface.lineCommands.perform(.surroundSelection(pair))
    }

    private var canInsertHTMLTag: Bool {
        canChangeDraftOptions && selectedSyntaxLanguage == .html && !surface.textView.hasMarkedText()
            && surface.textView.selectedRanges.count == 1
    }

    private func htmlTagItems(shortcuts: Bool = false) -> [NSMenuItem] {
        let tags = EditorHTMLElement.allCases.map { tag in
            let item = BrowserMenus.item(tag.title, #selector(insertHTMLTag(_:)), target: self)
            item.representedObject = tag.rawValue
            item.toolTip = tag.opening + "…" + tag.closing
            return item
        }
        return tags + [.separator(), BrowserMenus.item("Insert HTML Link…", #selector(insertMarkupLink(_:)),
            key: shortcuts ? "k" : "", target: self)]
    }

    @objc private func insertHTMLTag(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let raw = sender.representedObject as? String,
              let tag = EditorHTMLElement(rawValue: raw) else { return }
        if sender.menu === htmlTagPicker.menu, !focusEditorFromToolbar() { return }
        surface.lineCommands.perform(.insertHTMLElement(tag))
    }
    private var canFormatMarkdown: Bool {
        !closing && !readOnlyPresentation && selectedSyntaxLanguage == .markdown
            && surface.textView.isEditable && !surface.textView.hasMarkedText()
            && surface.textView.selectedRanges.count == 1
    }

    private var hasMarkdownFormattingSelection: Bool {
        canFormatMarkdown && surface.textView.selectedRange().length > 0
    }

    private func updateMarkdownFormatting() {
        let enabled = hasMarkdownFormattingSelection
        for case let button as NSButton in markdownFormatting.arrangedSubviews where button !== markdownStylePicker {
            button.isEnabled = enabled
        }
        markdownStylePicker.isEnabled = canFormatMarkdown
    }

    private func markdownBlockStyleItems() -> [NSMenuItem] {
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

    private func markdownInlineItems(shortcuts: Bool) -> [NSMenuItem] {
        let styles = EditorMarkdownFormat.allCases.map { style in
            let item = BrowserMenus.item(style.title, #selector(formatMarkup(_:)), key: shortcuts ? style.key : "", target: self)
            item.tag = style.rawValue
            return item
        }
        return styles + [BrowserMenus.item("Insert Markdown Link…", #selector(insertMarkupLink(_:)), key: shortcuts ? "k" : "", target: self)]
    }

    private func isMarkdownStyleMenu(_ sender: Any?) -> Bool {
        var parent = (sender as? NSMenuItem)?.menu
        while let menu = parent {
            if menu === markdownStylePicker.menu { return true }
            parent = menu.supermenu
        }
        return false
    }

    private func isMarkupToolbarMenu(_ sender: Any?) -> Bool {
        guard let menu = (sender as? NSMenuItem)?.menu else { return false }
        return isMarkdownStyleMenu(sender) || menu === htmlTagPicker.menu
    }

    @objc private func setMarkdownBlockStyle(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let style = EditorMarkdownBlockStyle(rawValue: sender.tag) else { return }
        if isMarkdownStyleMenu(sender), !focusEditorFromToolbar() { return }
        surface.lineCommands.perform(.markdownBlockStyle(style))
    }

    @objc private func toggleMarkdownTask(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender) else { return }
        if isMarkdownStyleMenu(sender), !focusEditorFromToolbar() { return }
        surface.lineCommands.perform(.toggleMarkdownTask)
    }

    @objc private func editMarkdownTable(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let action = EditorMarkdownTableAction(rawValue: sender.tag) else { return }
        if isMarkdownStyleMenu(sender), !focusEditorFromToolbar() { return }
        surface.lineCommands.perform(.markdownTable(action))
    }

    private func focusEditorFromToolbar() -> Bool {
        guard !closing, let window, window.isKeyWindow, window.attachedSheet == nil,
              !surface.textView.hasMarkedText(), (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        return window.firstResponder === surface.textView || window.makeFirstResponder(surface.textView)
    }

    @objc private func formatMarkup(_ sender: Any?) {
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

    private var markupLinkStyle: EditorLinkMarkup? {
        if hasMarkdownFormattingSelection { return .markdown }
        if canInsertHTMLTag { return .html }
        return nil
    }

    @objc private func insertMarkupLink(_ sender: Any?) {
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
    @objc private func adjustEditorSelection(_ sender: NSMenuItem) {
        guard !closing, let direction = EditorSelectionAdjustment(rawValue: sender.tag) else { return }
        surface.lineCommands.adjustSelection(direction)
    }
    @objc private func changeCodeFold(_ sender: NSMenuItem) {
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
    @objc private func toggleVisibleScopeFold(_ sender: Any?) {
        guard !closing, let window, window.isKeyWindow, window.attachedSheet == nil,
              surface.toggleVisibleScopeFold() else { return }
        window.makeFirstResponder(surface.textView)
    }
    @objc private func performLineCommand(_ sender: NSMenuItem) {
        guard !closing, surface.lineCommands.canPerform else { return }
        let command: EditorLineCommand
        switch sender.tag {
        case 0: command = .duplicateSelectedLines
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
    private var selectedSyntaxLanguage: TextSyntaxLanguage? {
        let languages = TextSyntaxLanguage.allCases
        guard languages.indices.contains(language.indexOfSelectedItem) else { return nil }
        return languages[language.indexOfSelectedItem]
    }
    private var lineCommentStyle: EditorLineCommentStyle? { selectedSyntaxLanguage?.lineCommentStyle }
    private var supportsJSONFormatting: Bool {
        selectedSyntaxLanguage == .json || selectedSyntaxLanguage == .jsonc
    }
    private var showsJSONMenu: Bool {
        supportsJSONPointerNavigation || selectedSyntaxLanguage == .jsonLines
    }

    private enum OutlineSyntaxCheck: Int, CaseIterable {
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

    private static let json5CheckTag = 26

    private var toolbarSyntaxCheck: (tag: Int, title: String, id: String)? {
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

    private func updateDocumentTools() {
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

    private func updateToolchainMenu(_ item: NSMenuItem) {
        let check = selectedToolchainSyntaxCheck
        item.isHidden = check == nil
        if let check { item.title = check.title; item.tag = check.rawValue }
    }

    private func updateToolchainFormatMenu(_ item: NSMenuItem) {
        let check = selectedToolchainSyntaxCheck
        item.isHidden = check?.formatter == nil || readOnlyPresentation
        if let check { item.title = item.action == #selector(formatToolchainSelection(_:)) ? check.formatSelectionTitle : check.formatTitle }
    }

    @objc private func formatDocumentFromToolbar(_ sender: NSButton) {
        let hasFormatter = selectedToolchainSyntaxCheck?.formatter != nil
        guard sender === formatDocumentButton, (supportsJSONFormatting || hasFormatter), !readOnlyPresentation,
              focusEditorFromToolbar() else { return }
        if hasFormatter { formatToolchainDraft(nil); return }
        let style = EditorJSONFormat.indented(surface.indentationPreferences)
        surface.lineCommands.perform(.formatJSON(style, allowsComments: selectedSyntaxLanguage == .jsonc))
    }

    @objc private func checkDocumentFromToolbar(_ sender: NSButton) {
        guard sender === checkDocumentButton, let check = toolbarSyntaxCheck, focusEditorFromToolbar() else { return }
        performSyntaxCheck(tag: check.tag)
    }

    @objc private func goToDelimitedCell(_ sender: NSMenuItem) {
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
            let work = Task.detached(priority: .userInitiated) {
                EditorDelimitedPreview.locateCell(address, in: text, delimiter: delimiter, cancelled: { Task.isCancelled })
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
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

    @objc private func copyDelimitedCellAddress(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window, let delimiter = documentPreviewFormat?.delimiter else { return }
        let generation = surface.generation, selection = surface.textView.selectedRange(), text = surface.textView.string
        let clipboard = navigationPasteboard, revision = clipboard.changeCount
        let work = Task.detached(priority: .userInitiated) {
            EditorDelimitedPreview.addressOfCell(containing: selection, in: text, delimiter: delimiter, cancelled: { Task.isCancelled })
        }
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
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

    @objc private func findMatchingDelimitedCells(_ sender: NSMenuItem) {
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

    private struct TableSortChoice: Sendable {
        let column: Int
        var ascending = true
        var keepsFirstRow = true
    }

    private struct TableDraft: Sendable {
        let text: String
        let generation: UUID
        let selection: NSRange
        let format: TextDocumentFormat
        let delimiter: EditorDelimitedPreview.Delimiter
    }

    private var canEditDelimitedTable: Bool {
        canChangeDraftOptions && documentPreviewFormat?.delimiter != nil && surface.textView.selectedRanges.count == 1
    }

    private func captureTableDraft() -> (TableDraft, NSWindow)? {
        guard canEditDelimitedTable, focusEditorFromToolbar(), let parent = window,
              let delimiter = documentPreviewFormat?.delimiter else { return nil }
        return (.init(text: surface.textView.string, generation: surface.generation, selection: surface.textView.selectedRange(),
                      format: surface.documentFormat, delimiter: delimiter), parent)
    }

    private func tableDraftIsCurrent(_ draft: TableDraft, in parent: NSWindow) -> Bool {
        let editing = surface.textView
        return !Task.isCancelled && !closing && !readOnlyPresentation && !documentWorking && window === parent && parent.isVisible
            && parent.attachedSheet == nil && editing.isEditable && !editing.hasMarkedText()
            && surface.generation == draft.generation && surface.documentFormat == draft.format && documentPreviewFormat?.delimiter == draft.delimiter
            && editing.selectedRanges.count == 1 && editing.selectedRange() == draft.selection
            && editing.string.utf16.elementsEqual(draft.text.utf16)
    }

    @objc private func sortDelimitedRows(_ sender: Any?) {
        guard let (draft, parent) = captureTableDraft() else { return }
        let preparation = Task.detached(priority: .userInitiated) {
            EditorDelimitedPreview.prepareSort(draft.text, delimiter: draft.delimiter, cancelled: { Task.isCancelled })
        }
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let prepared = await withTaskCancellationHandler { await preparation.value } onCancel: { preparation.cancel() }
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
            let sorting = Task.detached(priority: .userInitiated) { () -> (EditorDelimitedPreview.TableEdit, TextDocumentValue?)? in
                guard let result = table.sort(column: choice.column, ascending: choice.ascending,
                                              keepsFirstRow: choice.keepsFirstRow, selection: draft.selection,
                                              cancelled: { Task.isCancelled }) else { return nil }
                if case .replacement(let edit) = result {
                    return (result, try? TextDocumentValue.edited(edit.text, format: draft.format))
                }
                return (result, nil)
            }
            let outcome = await withTaskCancellationHandler { await sorting.value } onCancel: { sorting.cancel() }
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

    private var notebookCellSelection: NSRange? {
        documentPreviewFormat == .notebook ? navigationSourceSelection(in: []) : nil
    }

    @objc private func copyNotebookCellSource(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window, let selection = notebookCellSelection else { return }
        let generation = surface.generation, text = surface.textView.string
        let clipboard = navigationPasteboard, revision = clipboard.changeCount
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let work = Task.detached(priority: .userInitiated) {
                EditorNotebookPreview.cellSource(in: text, selection: selection, cancelled: { Task.isCancelled })
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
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

    @objc private func moveDelimitedColumn(_ sender: Any?) {
        guard let (draft, parent) = captureTableDraft() else { return }
        let preparation = Task.detached(priority: .userInitiated) {
            EditorDelimitedPreview.prepareColumnMove(draft.text, delimiter: draft.delimiter, selection: draft.selection,
                cancelled: { Task.isCancelled })
        }
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let prepared = await withTaskCancellationHandler { await preparation.value } onCancel: { preparation.cancel() }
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
            let moving = Task.detached(priority: .userInitiated) { () -> (EditorDelimitedPreview.TableEdit, TextDocumentValue?)? in
                guard let edit = move.move(to: destination, cancelled: { Task.isCancelled }) else { return nil }
                if case .replacement(let replacement) = edit {
                    return (edit, try? TextDocumentValue.edited(replacement.text, format: draft.format))
                }
                return (edit, nil)
            }
            let result = await withTaskCancellationHandler { await moving.value } onCancel: { moving.cancel() }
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

    @objc private func editDelimitedRow(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let command = EditorDelimitedPreview.RowCommand(rawValue: sender.tag) else { return }
        editDelimitedTable(title: command.title, completion: command.completion) { draft in
            EditorDelimitedPreview.editRow(command, in: draft.text, delimiter: draft.delimiter, selection: draft.selection,
                cancelled: { Task.isCancelled })
        }
    }

    @objc private func editDelimitedColumn(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let command = EditorDelimitedPreview.ColumnCommand(rawValue: sender.tag) else { return }
        editDelimitedTable(title: command.title, completion: command.completion) { draft in
            EditorDelimitedPreview.editColumn(command, in: draft.text, delimiter: draft.delimiter, selection: draft.selection,
                cancelled: { Task.isCancelled })
        }
    }

    @objc private func renameDelimitedHeading(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let (draft, parent) = captureTableDraft() else { return }
        let preparation = Task.detached(priority: .userInitiated) {
            EditorDelimitedPreview.prepareColumnHeading(draft.text, delimiter: draft.delimiter, selection: draft.selection,
                cancelled: { Task.isCancelled })
        }
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            let result = await withTaskCancellationHandler { await preparation.value } onCancel: { preparation.cancel() }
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

    private func editDelimitedTable(title: String, completion: String,
                                    transform: @escaping @Sendable (TableDraft) -> EditorDelimitedPreview.TableEdit?) {
        guard let (draft, parent) = captureTableDraft() else { return }
        navigationChoice = Task { [weak self, weak parent] in
            defer { self?.navigationChoice = nil }
            guard let self, let parent else { return }
            await applyDelimitedTableEdit(draft, in: parent, title: title, completion: completion, transform: transform)
        }
    }

    private func applyDelimitedTableEdit(_ draft: TableDraft, in parent: NSWindow, title: String, completion: String,
        transform: @escaping @Sendable (TableDraft) -> EditorDelimitedPreview.TableEdit?) async {
        let work = Task.detached(priority: .userInitiated) { () -> (EditorDelimitedPreview.TableEdit, TextDocumentValue?)? in
            guard let edit = transform(draft) else { return nil }
            if case .replacement(let replacement) = edit {
                let updated = (draft.text as NSString).replacingCharacters(in: replacement.range, with: replacement.text)
                return (edit, try? TextDocumentValue.edited(updated, format: draft.format))
            }
            return (edit, nil)
        }
        let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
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

    private var canChangeDraftOptions: Bool {
        !closing && !readOnlyPresentation && !documentWorking && surface.textView.isEditable
            && window?.isKeyWindow == true && window?.attachedSheet == nil && navigationChoice == nil
            && (window?.firstResponder as? NSTextView)?.hasMarkedText() != true
    }

    private func indentationCommands() -> [NSMenuItem] {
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

    private func updateIndentationButton() {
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

    @objc private func showIndentationMenu(_ sender: NSButton) {
        guard canChangeDraftOptions else { return }
        let menu = NSMenu(title: "Indentation")
        indentationCommands().forEach(menu.addItem)
        menu.popUp(positioning: nil, at: .init(x: 0, y: sender.bounds.maxY), in: sender)
    }

    @objc private func chooseIndentation(_ item: NSMenuItem) {
        guard validateUserInterfaceItem(item), let choice = EditorIndentationChoice(rawValue: item.tag),
              window?.makeFirstResponder(surface.textView) == true else { return }
        surface.chooseIndentation(choice)
    }

    @objc private func chooseProjectIndentation(_ item: NSMenuItem) {
        chooseProjectConfiguration(item, change: .indentation)
    }

    @objc private func applyProjectWhitespace(_ item: NSMenuItem) {
        chooseProjectConfiguration(item, change: .whitespace)
    }

    private enum ProjectConfigurationChange: Sendable { case indentation, whitespace }
    private enum ProjectConfigurationPlan: Sendable {
        case indentation(LocalEditorConfigIndentation)
        case whitespace(EditorProjectWhitespaceEdit, TextDocumentValue)
        case unchanged
    }

    private func chooseProjectConfiguration(_ item: NSMenuItem, change: ProjectConfigurationChange) {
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

    private func readProjectConfiguration(for source: EditorFileComparisonSource, change: ProjectConfigurationChange,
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

    @objc private func convertIndentation(_ item: NSMenuItem) {
        guard validateUserInterfaceItem(item), let conversion = EditorIndentationConversion(rawValue: item.tag),
              window?.makeFirstResponder(surface.textView) == true else { return }
        surface.lineCommands.perform(.convertIndentation(conversion, width: surface.indentationPreferences.tabStopColumns,
            language: selectedSyntaxLanguage ?? .plain))
    }

    private func lineEndingCommands() -> [NSMenuItem] {
        TextDocumentFormat.LineEnding.allCases.map { ending in
            let title = ending == .lf ? "LF (macOS and Unix)" : "CRLF (Windows)"
            let item = BrowserMenus.item(title, #selector(chooseLineEnding(_:)), target: self)
            item.tag = ending.rawValue
            return item
        }
    }

    @objc private func showLineEndingMenu(_ sender: NSButton) {
        guard canChangeDraftOptions, surface.canChooseLineEnding else { return }
        let menu = NSMenu(title: "Line Endings")
        lineEndingCommands().forEach(menu.addItem)
        menu.popUp(positioning: nil, at: .init(x: 0, y: sender.bounds.maxY), in: sender)
    }

    @objc private func chooseLineEnding(_ item: NSMenuItem) {
        guard validateUserInterfaceItem(item), let value = TextDocumentFormat.LineEnding(rawValue: item.tag),
              window?.makeFirstResponder(surface.textView) == true else { return }
        surface.chooseLineEnding(value)
    }

    private func schemaCommands() -> [NSMenuItem] {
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

    private func updateSchemaButton() {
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

    @objc private func showSchemaMenu(_ sender: NSButton) {
        guard supportsJSONFormatting, let window, !closing,
              window.isKeyWindow, window.attachedSheet == nil, navigationChoice == nil,
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
              window.makeFirstResponder(surface.textView) else { return }
        let menu = NSMenu(title: "JSON Schema")
        if let schema = jsonSchemaSnapshot { menu.addItem(.sectionHeader(title: schema.fileName ?? "Local JSON Schema")) }
        schemaCommands().forEach(menu.addItem)
        menu.popUp(positioning: nil, at: .init(x: 0, y: sender.bounds.maxY), in: sender)
    }

    private var canCompleteWithJSONSchema: Bool {
        canChooseNavigationTarget && supportsJSONFormatting && surface.textView.isEditable
            && !surface.textView.hasMarkedText() && surface.textView.selectedRanges.count == 1
    }

    private var canInspectJSONSchema: Bool {
        canChooseNavigationTarget && supportsJSONFormatting && jsonSchemaSnapshot != nil
            && !surface.textView.hasMarkedText() && surface.textView.selectedRanges.count == 1
    }

    private var canShowDocumentStatistics: Bool {
        !closing && !documentWorking && navigationChoice == nil && window?.isKeyWindow == true
            && window?.attachedSheet == nil && surface.canGoToLine && !surface.textView.hasMarkedText()
    }

    @objc private func showDocumentStatistics(_ sender: Any?) {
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

    @objc private func showJSONSchemaDetails(_ sender: Any?) {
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

    @objc private func forgetJSONSchema(_ sender: Any?) {
        guard canChooseNavigationTarget, jsonSchemaSnapshot != nil else { return }
        jsonSchemaSnapshot = nil
        reportNavigation("Local JSON schema removed.")
    }

    private static func chooseJSONSchema(in parent: NSWindow, directory: URL?, prompt: String) async -> URL? {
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

    @objc private func completeWithJSONSchema(_ sender: Any?) {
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

    private var canGoToIssue: Bool {
        !closing && navigationChoice == nil
            && window?.isKeyWindow == true && window?.attachedSheet == nil
            && (window?.firstResponder as? NSTextView)?.hasMarkedText() != true
            && surface.textView.selectedRanges.count == 1 && !surface.issues.isEmpty
    }

    private var supportsJSONPointerNavigation: Bool { supportsJSONFormatting || selectedSyntaxLanguage == .json5 }

    private var canUseJSONPointer: Bool {
        canChooseNavigationTarget && supportsJSONPointerNavigation && surface.canGoToLine
            && surface.textView.selectedRanges.count == 1 && !surface.textView.hasMarkedText()
    }

    private var canCopyJSONPointer: Bool {
        guard let preview = focusedDocumentPreview else { return canUseJSONPointer }
        return canNavigateEditorAreas && supportsJSONFormatting && preview.canNavigate
            && window?.firstResponder === preview.structure && preview.structure?.selectedJSONPointerOffset != nil
    }

    private var canUseJSONRecordPointer: Bool {
        selectedSyntaxLanguage == .jsonLines && canChooseNavigationTarget && surface.canGoToLine
            && surface.textView.selectedRanges.count == 1 && !surface.textView.hasMarkedText()
    }

    private var xmlXPathSelection: NSRange? {
        guard selectedSyntaxLanguage == .xml else { return nil }
        return navigationSourceSelection(in: [.xml, .propertyList])
    }

    private var tomlPathSelection: NSRange? {
        guard selectedSyntaxLanguage == .toml else { return nil }
        return navigationSourceSelection(in: [.toml])
    }

    private func canGoToSourceReference(in language: TextSyntaxLanguage?) -> Bool {
        selectedSyntaxLanguage == language && canChooseNavigationTarget && surface.canGoToLine && !surface.textView.hasMarkedText()
    }

    @objc private func goToTOMLKeyPath(_ sender: Any?) {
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

    @objc private func goToElementXPath(_ sender: Any?) {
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

    @objc private func goToSubtitleTime(_ sender: Any?) {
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

    private var supportsXMLReferenceNavigation: Bool {
        selectedSyntaxLanguage == .xml && documentPreviewFormat != .propertyList
    }

    @objc private func goToXMLElementID(_ sender: Any?) {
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

    private enum SourceReferenceLookup: Sendable {
        case found(Int, String), notice(String)
    }

    private func goToSourceReference(in language: TextSyntaxLanguage, title: String, confirm: String, message: String,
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

    private var selectedCitationKey: String? {
        guard !closing, navigationChoice == nil, selectedSyntaxLanguage == .bibtex,
              navigationSourceSelection(in: []) != nil else { return nil }
        return surface.currentSearchScope?.name
    }

    @objc private func copyCitationKey(_ sender: Any?) {
        guard let key = selectedCitationKey else { return }
        let clipboard = navigationPasteboard
        copyNavigationReference(key, to: clipboard, expectedRevision: clipboard.changeCount,
            kind: "citation key", success: "Copied the citation key.")
    }

    private func navigationSourceSelection(in structureFormats: [EditorDocumentPreview.Format]) -> NSRange? {
        guard let parent = window, parent.isKeyWindow, parent.attachedSheet == nil, !surface.textView.hasMarkedText() else { return nil }
        if let preview = focusedDocumentPreview {
            guard let format = documentPreviewFormat, structureFormats.contains(format), preview.canNavigate,
                  parent.firstResponder === preview.structure, let offset = preview.structure?.selectedSource?.offset else { return nil }
            return .init(location: offset, length: 0)
        }
        guard parent.firstResponder === surface.textView, surface.textView.selectedRanges.count == 1 else { return nil }
        return surface.textView.selectedRange()
    }

    @objc private func copyTOMLKeyPath(_ sender: Any?) {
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

    @objc private func copyElementXPath(_ sender: Any?) {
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

    private var navigationPasteboard: NSPasteboard {
        #if DEBUG
        if let navigationPasteboardForVerification { return navigationPasteboardForVerification }
        #endif
        return .general
    }

    private func copyNavigationReference(_ value: String, to clipboard: NSPasteboard, expectedRevision: Int?,
                                         kind: String, success: String) {
        guard navigationPasteboard === clipboard, clipboard.changeCount == expectedRevision else {
            reportNavigation("The clipboard changed. Copy the \(kind) again.")
            return
        }
        clipboard.clearContents()
        reportNavigation(clipboard.setString(value, forType: .string) ? success : "Could not write the \(kind) to the clipboard.")
    }

    private enum JSONNavigationAction: Int, Sendable { case jump, copy, follow, followDocumentPointer }

    private enum JSONNavigationResult: Sendable {
        case jump(LocalJSONPointer.Lookup<Int>), copy(LocalJSONPointer.Lookup<String>)
        case reference(LocalJSONCheck.SchemaReferenceLocation)
        case documentPointer(LocalJSONPointer.Lookup<Int>)
    }

    @objc private func performJSONPointer(_ sender: NSMenuItem) {
        guard let action = JSONNavigationAction(rawValue: sender.tag), action == .jump || action == .copy else { return }
        performJSONNavigation(action)
    }

    @objc private func followJSONDocumentReference(_ sender: Any?) { performJSONNavigation(.followDocumentPointer) }

    private func performJSONNavigation(_ action: JSONNavigationAction) {
        let record = selectedSyntaxLanguage == .jsonLines
        let canNavigate = if action == .follow { supportsJSONFormatting && canUseJSONPointer }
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
                if surface.goToTextOffset(offset, generation: generation) { reportNavigation("Found the JSON value.") }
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
                reportNavigation(record ? "Select a $ref that points to a value in this record."
                    : "Select a $ref with a pointer such as #/services/0 that matches a value in this document.")
            case .copy(.missing): reportNavigation("Place the caret within a JSON value to copy its pointer.")
            case .jump(.invalidDocument), .documentPointer(.invalidDocument), .copy(.invalidDocument):
                reportNavigation(record ? "Check this record for incomplete JSON or repeated keys before using a pointer."
                    : "Check JSON for incomplete syntax or repeated keys before using a pointer.")
            case .jump(.limit), .documentPointer(.limit), .copy(.limit): reportNavigation("This document or pointer exceeds the JSON navigation limit.")
            }
        }
    }

    private var diagnosticFormatName: String { documentPreviewFormat?.name ?? selectedSyntaxLanguage?.title ?? "Draft" }

    private func displayDiagnostics(_ presentation: EditorDiagnostics) {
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

    private var issueRepairAtCaret: EditorDiagnostic? {
        guard !closing, surface.textView.isEditable,
              !surface.textView.hasMarkedText(), surface.textView.selectedRanges.count == 1,
              let language = selectedSyntaxLanguage, let issue = surface.issues.first,
              issue.repair(in: language) != nil else { return nil }
        let caret = surface.textView.selectedRange()
        guard caret.length == 0,
              caret.location == issue.offset || issue.marksPreviousCharacter && caret.location == issue.offset - 1 else { return nil }
        return issue
    }

    private func updateIssueRepair() {
        let issue = issueRepairAtCaret
        let hidden = issue == nil
        let message = issue?.message
        guard repairIssueButton.isHidden != hidden || repairIssueButton.toolTip != message else { return }
        repairIssueButton.isHidden = hidden
        repairIssueButton.toolTip = message
        let format = diagnosticFormatName
        repairIssueButton.setAccessibilityLabel(issue.map { "Fix \(format) issue. \($0.message)" } ?? "Fix Issue")
    }

    @objc private func repairIssueAtCaret(_ sender: NSButton) {
        guard sender === repairIssueButton, let issue = issueRepairAtCaret else { return }
        surface.repairDiagnostic(issue, generation: surface.generation, reveal: false)
    }

    @objc private func goToIssue(_ sender: NSMenuItem) {
        guard canGoToIssue, let direction = EditorJumpDirection(rawValue: sender.tag) else { return }
        let offset = surface.textView.selectedRange().location
        let issues = surface.issues
        let issue = direction == .next ? issues.first { $0.offset > offset } ?? issues.first
            : issues.last { $0.offset < offset } ?? issues.last
        if let issue { visitIssue(issue, generation: surface.generation) }
    }

    @objc private func openIssues(_ sender: Any?) {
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

    private func visitIssue(_ issue: EditorDiagnostic, generation: UUID) {
        if surface.goToDiagnostic(issue, generation: generation) { reportNavigation(issue.message) }
    }

    private var currentXMLTagOutline: NativeTextEditorSurface.OutlinePresentation? {
        currentStructureOutline(for: .xml)
    }

    private func currentStructureOutline(for syntax: TextSyntaxLanguage) -> NativeTextEditorSurface.OutlinePresentation? {
        guard canChooseNavigationTarget, selectedSyntaxLanguage == syntax, !surface.textView.hasMarkedText(),
              let outline = surface.outlinePresentation, outline.language == syntax,
              outline.generation == surface.generation else { return nil }
        return outline
    }

    private func updateJSONReferenceCommand(_ item: NSMenuItem?, following: Bool) {
        let record = selectedSyntaxLanguage == .jsonLines
        item?.isHidden = !supportsJSONPointerNavigation && !record
        if following {
            item?.title = record ? "Follow JSON Pointer in Record" : "Follow JSON Pointer in $ref"
        } else {
            item?.title = record ? "Find References in JSON Record…" : "Find References to JSON Value…"
        }
    }

    private func updateLanguageCommands() {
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
        go?.item(withTitle: "Find CMake Command Calls…")?.isHidden = selectedSyntaxLanguage != .cmake
        go?.item(withTitle: "Go to CMake Command Definition")?.isHidden = selectedSyntaxLanguage != .cmake
        go?.item(withTitle: "Go to Referenced Cargo Feature")?.isHidden = !supportsCargoFeatures
        go?.item(withTitle: "Find Makefile Dependents…")?.isHidden = selectedSyntaxLanguage != .makefile
        go?.item(withTitle: "Find Docker Stage References…")?.isHidden = selectedSyntaxLanguage != .dockerfile
        go?.item(withTitle: "Review YAML Anchors…")?.isHidden = selectedSyntaxLanguage != .yaml
        go?.item(withTitle: "Review systemd Relationships…")?.isHidden = selectedSyntaxLanguage != .systemdUnit
        updateTaskfileCommands(in: go)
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

    private var canRenameXMLElement: Bool {
        !readOnlyPresentation && !documentWorking && currentXMLTagOutline?.value.availability == .ready
    }

    private var selectedPropertyListBoolean: EditorPropertyListStructure.BooleanValue? {
        guard !readOnlyPresentation, !documentWorking, canNavigateEditorAreas, surface.textView.isEditable,
              documentPreviewFormat == .propertyList, let preview = focusedDocumentPreview, preview.canNavigate else { return nil }
        return preview.structure?.selectedPropertyListBoolean
    }

    private struct PropertyListBooleanCommand {
        let value: EditorPropertyListStructure.BooleanValue
        let generation: UUID
    }

    @objc private func togglePropertyListBoolean(_ sender: Any?) {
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

    private var canRenameJSONProperty: Bool {
        guard !readOnlyPresentation, !documentWorking, canNavigateEditorAreas, supportsJSONFormatting,
              surface.textView.isEditable else { return false }
        if canChooseNavigationTarget { return surface.textView.selectedRanges.count == 1 }
        guard let preview = focusedDocumentPreview else { return false }
        return preview.canNavigate && preview.structure?.selectedJSONProperty != nil
    }

    @objc private func findJSONPointerReferences(_ sender: Any?) {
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

    @objc private func findMatchingJSONProperties(_ sender: Any?) {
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

    @objc private func renameJSONProperty(_ sender: Any?) {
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

    private var missingXMLClosingTag: EditorMarkupSyntax.MissingClosingTag? {
        guard !readOnlyPresentation else { return nil }
        return currentXMLTagOutline?.value.diagnostic?.xmlClosingTag
    }

    @objc private func insertMissingXMLClosingTag(_ sender: Any?) {
        guard let tag = missingXMLClosingTag, surface.lineCommands.canPerform else { return }
        surface.lineCommands.perform(.insertXMLClosingTag(tag))
    }

    @objc private func renameXMLElement(_ sender: Any?) {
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

    private var canShiftSubtitleTimings: Bool {
        EditorSubtitleSyntax.Format(selectedSyntaxLanguage) != nil && !readOnlyPresentation && !documentWorking
            && canChooseNavigationTarget && surface.lineCommands.canPerform && surface.textView.selectedRanges.count == 1
    }

    private var canCopySubtitleFormat: Bool {
        EditorSubtitleSyntax.Format(selectedSyntaxLanguage) != nil && canChooseNavigationTarget
            && navigationSourceSelection(in: []) != nil
    }

    private func updateSubtitleCopyCommand(_ item: NSMenuItem) {
        let format = EditorSubtitleSyntax.Format(selectedSyntaxLanguage)
        item.isHidden = format == nil
        if let format { item.title = "Copy as \(format.counterpart.title)" }
    }

    @objc private func copyInOtherSubtitleFormat(_ sender: Any?) {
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

    @objc private func shiftSubtitleTimings(_ sender: Any?) {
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
            let prepare = Task.detached(priority: .userInitiated) {
                let edit = try EditorSubtitleSyntax.shift(text, format: kind, by: amount, selecting: selection)
                let replacement = (text as NSString).replacingCharacters(in: edit.range, with: edit.text)
                let value = try TextDocumentValue.edited(replacement, format: format)
                return (edit, value)
            }
            do {
                let (edit, value) = try await withTaskCancellationHandler { try await prepare.value } onCancel: { prepare.cancel() }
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

    private var canRenameTOMLKey: Bool {
        selectedSyntaxLanguage == .toml && !readOnlyPresentation && !documentWorking && canChooseNavigationTarget
            && surface.lineCommands.canPerform && surface.textView.selectedRanges.count == 1
    }

    @objc private func renameTOMLKey(_ sender: Any?) {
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

    @objc private func checkXMLTags(_ sender: Any?) {
        guard let outline = currentXMLTagOutline else { return }
        reportStructureCheck(outline, complete: "No unmatched XML tags found.",
                             partial: "Traverse could only check part of the XML tag structure.")
    }

    private func reportStructureCheck(_ outline: NativeTextEditorSurface.OutlinePresentation,
                                      complete: String, partial: String) {
        if let diagnostic = outline.value.diagnostic {
            surface.presentDiagnostics([diagnostic], for: outline.generation)
            visitIssue(diagnostic, generation: outline.generation)
        } else {
            reportNavigation(outline.value.availability == .ready ? complete : partial)
        }
    }

    private func canCheckDocumentSyntax(_ tag: Int) -> Bool {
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

    @objc private func checkDocumentSyntax(_ sender: NSMenuItem) { performSyntaxCheck(tag: sender.tag) }

    private func performSyntaxCheck(tag: Int) {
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

    private var selectedToolchainSyntaxCheck: EditorToolchainSyntaxCheck? {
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

    private var supportsJavaScriptModuleCheck: Bool {
        let edition = AppFeatureAvailability.policy.edition
        return (edition == .preview || edition == .development) && selectedSyntaxLanguage == .javascript
            && ["js", "mjs", ""].contains((openSearchName as NSString).pathExtension.lowercased())
    }

    private var offersClangStandard: Bool { selectedToolchainSyntaxCheck?.tool.defaultClangStandard != nil }

    private enum ToolchainModeChoice { case clangStandard, pythonGrammar, swiftLanguageMode, nodeExecutable }

    @objc private func checkWithClangStandard(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let check = selectedToolchainSyntaxCheck, let window else { return }
        performToolchainCheck(check, in: window, choosing: .clangStandard)
    }

    @objc private func checkWithPythonGrammar(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let window else { return }
        performToolchainCheck(.python, in: window, choosing: .pythonGrammar)
    }

    @objc private func checkWithSwiftLanguageMode(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let window else { return }
        performToolchainCheck(.swift, in: window, choosing: .swiftLanguageMode)
    }

    @objc private func checkAsJavaScriptModule(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let window else { return }
        performToolchainCheck(.javaScriptModule, in: window)
    }

    private func performToolchainCheck(_ check: EditorToolchainSyntaxCheck, in parent: NSWindow, choosing: ToolchainModeChoice? = nil) {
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

    private var canApplyCompilerFix: Bool {
        !closing && !readOnlyPresentation && !documentWorking && surface.textView.isEditable
    }

    private enum CompilerIssueChoice: Sendable { case visit(Int), apply(Int) }

    private func showCompilerFixes(_ fixes: [Int: EditorIndentationReplacement], issues: [EditorDiagnostic], draft: String,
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

    private func showSyntaxIssues(_ presentation: EditorDiagnostics, title: String, usedSchema: Bool,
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

    private func issueCount(_ issues: [EditorDiagnostic], more: Bool) -> String {
        more ? "\(issues.count.formatted())+ issues" : issues.count == 1 ? "1 issue" : "\(issues.count.formatted()) issues"
    }

    private enum IssueChoice: Sendable {
        case goTo(EditorDiagnostic), copy(EditorDiagnostic)
    }

    private func makeIssueSheet(title: String, count: String, issues: [EditorDiagnostic],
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

    private func deliverIssueChoice(_ choice: IssueChoice, generation: UUID, clipboard: NSPasteboard, revision: Int) {
        guard surface.generation == generation else { return }
        switch choice {
        case .goTo(let issue): visitIssue(issue, generation: generation)
        case .copy(let issue):
            let message = issue.message.split(whereSeparator: \.isNewline).joined(separator: " ")
            copyNavigationReference("Line \(issue.line), column \(issue.column) — \(message)", to: clipboard,
                expectedRevision: revision, kind: "issue", success: "Copied the issue.")
        }
    }

    @objc private func performFind(_ sender: NSMenuItem) {
        guard window?.isKeyWindow == true, window?.isVisible == true, !closing, window?.attachedSheet == nil,
              let action = NSTextFinder.Action(rawValue: sender.tag) else { return }
        if let preview = focusedDocumentPreview {
            preview.performFind(action, sender: sender)
            return
        }
        surface.find.perform(action)
    }

    private var focusedDocumentPreview: EditorDocumentPreviewPane? {
        guard let preview = documentViewport?.preview, preview.ownsFocus(window?.firstResponder) else { return nil }
        return preview
    }
    private var canFormatJSONAndSave: Bool {
        !closing && supportsJSONFormatting && saveButton.isEnabled && onSave != nil
            && surface.lineCommands.canPrepareFormatForSave
    }

    private var canFormatToolchainDraft: Bool {
        selectedToolchainSyntaxCheck?.formatter != nil && canChooseNavigationTarget && canApplyCompilerFix
            && !surface.textView.hasMarkedText()
    }

    private var canFormatToolchainSelection: Bool {
        canFormatToolchainDraft && surface.textView.selectedRanges.count == 1 && surface.textView.selectedRange().length > 0
    }

    @objc private func formatToolchainDraft(_ sender: Any?) { formatToolchain(onlySelection: false) }

    @objc private func formatToolchainSelection(_ sender: Any?) {
        guard canFormatToolchainSelection else { return }
        formatToolchain(onlySelection: true)
    }

    private func formatToolchain(onlySelection: Bool) {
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

    @objc private func formatJSONAndSave(_ sender: Any?) {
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
    @objc private func saveDocument(_ sender: Any?) { if !closing && window?.isKeyWindow == true && saveButton.isEnabled { onSave?() } }
    @objc private func saveDocumentAs(_ sender: Any?) { if !closing && window?.isKeyWindow == true && saveAsButton.isEnabled { onSaveAs?() } }
    @objc private func saveTextCopy(_ sender: Any?) { if !closing && window?.isKeyWindow == true && !textCopyButton.isHidden && textCopyButton.isEnabled { onTextCopy?() } }
    @objc private func publishICloudCopy(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canPublishCloudCopy, canPublishICloudDraft?() != false { onPublishICloudCopy?() }
    }
    @objc private func reviewICloudCopies(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canReviewCloudCopies { onReviewICloudCopies?() }
    }
    @objc private func publishGoogleDriveCopy(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canPublishCloudCopy { onPublishGoogleDriveCopy?() }
    }
    @objc private func publishConnectedDraft(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canPublishCloudCopy, canPublishConnectedDraft?() == true { onPublishConnectedDraft?() }
    }
    @objc private func saveDropboxChanges(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canPublishCloudCopy, canSaveDropboxChanges?() == true { onSaveDropboxChanges?() }
    }
    @objc private func saveConnectedOriginal(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canPublishCloudCopy, canSaveConnectedOriginal?() == true { onSaveConnectedOriginal?() }
    }
    @objc private func reviewGoogleDriveCopies(_ sender: Any?) {
        if !closing, window?.isKeyWindow == true, canReviewCloudCopies { onReviewGoogleDriveCopies?() }
    }
    @objc private func showTextCopyResults(_ sender: Any?) {
        guard !closing, window?.isKeyWindow == true, !textCopyResultsButton.isHidden, textCopyResultsButton.isEnabled else { return }
        guard copyResults.count > 1 else { onTextCopyResults?(copyResults.first?.id); return }
        let menu = NSMenu()
        for result in copyResults {
            let item = NSMenuItem(title: result.title, action: #selector(showExactTextCopyResult(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = result.id.uuidString; menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: .init(x: 0, y: textCopyResultsButton.bounds.height), in: textCopyResultsButton)
    }
    @objc private func showExactTextCopyResult(_ sender: NSMenuItem) {
        guard !closing, window?.isKeyWindow == true, textCopyResultsButton.isEnabled,
              let raw = sender.representedObject as? String, let record = UUID(uuidString: raw),
              copyResults.contains(where: { $0.id == record }) else { return }
        onTextCopyResults?(record)
    }
    @objc private func reloadDocument(_ sender: Any?) { if !closing && window?.isKeyWindow == true && reloadButton.isEnabled { onReload?() } }
    @objc private func reviewBeforeSave(_ sender: Any?) {
        if !closing && window?.isKeyWindow == true && beforeSaveButton.isEnabled { onRefusedVersion?(.before) }
    }
    @objc private func reviewEditedSave(_ sender: Any?) {
        if !closing && window?.isKeyWindow == true && editedSaveButton.isEnabled { onRefusedVersion?(.edited) }
    }
    @objc private func reviewVersions(_ sender: Any?) { if !closing && window?.isKeyWindow == true && recoveryButton.isEnabled { onRecovery?() } }
    @objc private func stopDocumentWork(_ sender: Any?) { if !closing && window?.isKeyWindow == true && stopButton.isEnabled { onStop?() } }
    @objc private func showGitLineCommit(_ sender: Any?) { gitLineReview?.lookUp() }
    @objc private func stopGitLineCommit(_ sender: Any?) { gitLineReview?.stop() }
    @objc private func findInSelection(_ sender: Any?) { surface.find.findInSelection() }
    @objc private func selectNextOccurrence(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender) else { return }
        if surface.selectNextOccurrence() == nil {
            reportNavigation("No additional occurrence to select.")
        }
    }

    @objc private func selectCodeNamesInScope(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender) else { return }
        surface.lineCommands.perform(.selectCodeNamesInScope)
    }

    @objc private func replaceSelectedOccurrences(_ sender: NSMenuItem) {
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
            let worker = Task.detached(priority: .userInitiated) {
                let matches = EditorFindMatches(text: text, query: "", options: .init(matchesCase: true),
                    ranges: selection.ranges, isComplete: true)
                return EditorFindPlan.replace(matches, with: replacement, format: format, cancelled: { Task.isCancelled })
            }
            let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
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

    @objc private func previewFindReplacements(_ sender: Any?) { surface.find.previewReplacements() }

    @objc private func findInCurrentScope(_ sender: NSMenuItem) {
        if validateUserInterfaceItem(sender) { surface.find.findInCurrentScope() }
    }

    @objc private func replaceOccurrencesInFile(_ sender: NSMenuItem) {
        guard canChooseNavigationTarget, let seed = surface.occurrenceSeed() else { return }
        surface.find.replaceOccurrences(of: seed.query, wholeWord: seed.wholeWord)
    }
    @objc private func showGoToLine(_ sender: Any?) {
        guard !closing, let window else { return }
        lineNavigation.present(in: window, surface: surface) { [weak self] in
            self?.reportNavigation("The text changed. Open Go to Line again.")
        }
    }
    @objc private func goToMatchingBracket(_ sender: Any?) {
        if selectedSyntaxLanguage == .xml {
            guard canChooseNavigationTarget, let counterpart = surface.matchingTagOffset else { return }
            surface.goToTextOffset(counterpart, generation: surface.generation)
        } else {
            navigateBrackets(.matching)
        }
    }
    @objc private func selectInsideBrackets(_ sender: Any?) { navigateBrackets(.enclosing) }
    @objc private func goToVisibleScope(_ sender: Any?) {
        if (sender as? NSButton) === scrollContextButton, canChooseVisibleScope,
           NSApp.currentEvent?.modifierFlags.contains(.option) == true {
            chooseVisibleScope(sender)
        } else {
            surface.goToVisibleScope()
        }
    }

    private var canChooseVisibleScope: Bool {
        !closing && navigationChoice == nil && window?.isKeyWindow == true && window?.attachedSheet == nil
            && surface.canGoToLine && surface.textView.selectedRanges.count == 1 && (surface.scrollContext?.scopes.count ?? 0) > 1
    }

    @objc private func chooseVisibleScope(_ sender: Any?) {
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
    @objc private func visitOutlineItem(_ sender: NSMenuItem) {
        guard canChooseNavigationTarget, let direction = EditorJumpDirection(rawValue: sender.tag),
              let entry = surface.adjacentOutlineEntry(toward: direction) else { return }
        surface.goToTextOffset(entry.offset, generation: surface.generation)
    }
    @objc private func goToEnclosingScope(_ sender: NSMenuItem) {
        guard canChooseNavigationTarget, let entry = surface.enclosingOutlineEntry else { return }
        surface.goToTextOffset(entry.offset, generation: surface.generation)
    }

    @objc private func goToTaskComment(_ sender: NSMenuItem) {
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
    @objc private func goToLastEdit(_ sender: NSMenuItem) {
        if validateUserInterfaceItem(sender) { surface.goToLastEdit() }
    }

    @objc private func toggleLineBookmark(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let line = surface.bookmarkCaretLine else { return }
        let wasBookmarked = surface.hasBookmark(on: line)
        let changed = surface.toggleBookmarkAtCaret()
        reportNavigation(changed ? (wasBookmarked ? "Bookmark removed." : "Bookmark added.")
            : "This editor can hold up to \(EditorLineBookmarks.maximumCount) bookmarks.")
    }

    @objc private func visitLineBookmark(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let direction = EditorJumpDirection(rawValue: sender.tag),
              let line = surface.bookmarkLine(toward: direction) else { return }
        surface.goToLine(line, generation: surface.generation)
    }

    @objc private func chooseLineBookmark(_ sender: NSMenuItem) {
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

    private var canChooseNavigationTarget: Bool {
        !closing && navigationChoice == nil && window?.isKeyWindow == true && window?.attachedSheet == nil
            && window?.firstResponder === surface.textView
    }

    @objc private func findLocalDeclaration(_ sender: Any?) {
        if supportsJSONFormatting { performJSONNavigation(.follow); return }
        if selectedSyntaxLanguage == .html || supportsXMLReferenceNavigation || selectedSyntaxLanguage?.isStylesheet == true
            || selectedSyntaxLanguage == .httpRequest || selectedSyntaxLanguage == .dotenv
            || selectedSyntaxLanguage == .dockerfile || selectedSyntaxLanguage == .makefile || selectedSyntaxLanguage == .nginx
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

    private var canFollowDraftReference: Bool {
        canChooseNavigationTarget && surface.canGoToLine
            && surface.textView.selectedRanges.count == 1 && surface.textView.selectedRange().length == 0
            && !surface.textView.hasMarkedText()
    }

    private var supportsCargoFeatures: Bool {
        selectedSyntaxLanguage == .toml && (openSearchName as NSString).lastPathComponent == "Cargo.toml"
    }

    @objc private func findCargoFeature(_ sender: Any?) {
        if supportsCargoFeatures { findDraftReference(.target) }
    }

    private var hasHCLReferenceAtCaret: Bool {
        guard selectedSyntaxLanguage == .hcl, surface.textView.selectedRanges.count == 1 else { return false }
        let selected = surface.textView.selectedRange()
        return selected.length == 0
            && EditorHCLSyntax.recognizesReference(in: surface.textView.string as NSString, at: selected.location)
    }

    private var hasBazelLabelAtCaret: Bool {
        selectedSyntaxLanguage == .starlark && EditorStarlarkOutline.isBazelBuildFile(openSearchName)
            && surface.hasLocalBazelLabelAtCaret
    }

    @objc private func findHTMLAnchorLinks(_ sender: Any?) {
        if selectedSyntaxLanguage == .html { findDraftReference(.references) }
    }

    @objc private func findXMLElementReferences(_ sender: Any?) {
        if supportsXMLReferenceNavigation { findDraftReference(.references) }
    }

    @objc private func findCSSCustomPropertyReferences(_ sender: Any?) {
        if selectedSyntaxLanguage?.isStylesheet == true { findDraftReference(.references) }
    }

    @objc private func findHTTPVariableReferences(_ sender: Any?) {
        if selectedSyntaxLanguage == .httpRequest { findDraftReference(.references) }
    }

    @objc private func findDotEnvVariableReferences(_ sender: Any?) {
        if selectedSyntaxLanguage == .dotenv { findDraftReference(.references) }
    }

    @objc private func findProtobufType(_ sender: Any?) {
        if selectedSyntaxLanguage == .protobuf { findDraftReference(.target) }
    }

    @objc private func findProtobufTypeReferences(_ sender: Any?) {
        if selectedSyntaxLanguage == .protobuf { findDraftReference(.references) }
    }

    @objc private func findPrismaType(_ sender: Any?) {
        if selectedSyntaxLanguage == .prisma { findDraftReference(.target) }
    }

    @objc private func findPrismaTypeReferences(_ sender: Any?) {
        if selectedSyntaxLanguage == .prisma { findDraftReference(.references) }
    }

    @objc private func findSQLCTEDeclaration(_ sender: Any?) {
        if selectedSyntaxLanguage == .sql { findDraftReference(.target) }
    }

    @objc private func reviewSQLStatements(_ sender: Any?) {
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

    @objc private func findGraphQLFragment(_ sender: Any?) {
        if selectedSyntaxLanguage == .graphql { findDraftReference(.target) }
    }

    @objc private func findGraphQLFragmentSpreads(_ sender: Any?) {
        if selectedSyntaxLanguage == .graphql { findDraftReference(.references) }
    }

    @objc private func findCMakeCommandDefinition(_ sender: Any?) {
        if selectedSyntaxLanguage == .cmake { findDraftReference(.target) }
    }

    @objc private func findCMakeCommandCalls(_ sender: Any?) {
        if selectedSyntaxLanguage == .cmake { findDraftReference(.references) }
    }

    @objc private func findMakefileDependents(_ sender: Any?) {
        if selectedSyntaxLanguage == .makefile { findDraftReference(.references) }
    }

    @objc private func findDockerStageReferences(_ sender: Any?) {
        if selectedSyntaxLanguage == .dockerfile { findDraftReference(.references) }
    }

    @objc private func findTaskfileDefinition(_ sender: Any?) {
        if supportsTaskfileNavigation { findDraftReference(.target) }
    }

    @objc private func findTaskfileCalls(_ sender: Any?) {
        if supportsTaskfileNavigation { findDraftReference(.references) }
    }

    private func findDraftReference(_ direction: EditorDraftReferenceDirection) {
        guard canFollowDraftReference, let parent = window, let language = selectedSyntaxLanguage else { return }
        let caret = surface.textView.selectedRange().location
        let generation = surface.generation
        let encoding = surface.documentFormat.encoding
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
            case .nginx:
                return EditorNginxSyntax.findUpstream(in: draft, at: caret, cancelled: { Task.isCancelled })
            case .starlark:
                return EditorStarlarkOutline.findLocalTarget(in: draft, at: caret, cancelled: { Task.isCancelled })
            case .sql:
                return EditorSQLCTENavigation.declaration(in: draft, at: caret, cancelled: { Task.isCancelled })
            case .graphql:
                return EditorGraphQLSyntax.findFragment(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .cmake:
                return EditorCMakeSyntax.findCommand(in: draft, at: caret, toward: direction, cancelled: { Task.isCancelled })
            case .toml:
                return EditorTOMLOutline.cargoFeature(in: draft, at: caret, cancelled: { Task.isCancelled })
            case .yaml:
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
                        case .nginx: "nginx upstream"
                        case .starlark: "Bazel target"
                        case .sql: "SQL CTE declaration"
                        case .graphql: "GraphQL fragment"
                        case .protobuf: "Protobuf type declaration"
                        case .prisma: "Prisma type declaration"
                        case .cmake: "CMake command definition"
                        case .toml: "Cargo feature declaration"
                        case .yaml: "Task definition"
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
                case (.cmake, .target): (title, confirm) = ("CMake Command Definitions", "Go to Definition")
                case (.cmake, .references): (title, confirm) = ("CMake Command Calls", "Go to Call")
                case (.toml, .target): (title, confirm) = ("Cargo Features", "Go to Feature")
                case (.makefile, .target): (title, confirm) = ("Makefile Targets", "Go to Target")
                case (.makefile, .references): (title, confirm) = ("Makefile Dependents", "Go to Prerequisite")
                case (.dockerfile, .references): (title, confirm) = ("Docker Stage References", "Go to Reference")
                case (.yaml, .target): (title, confirm) = ("Task Definitions", "Go to Definition")
                case (.yaml, .references): (title, confirm) = ("Task Calls", "Go to Call")
                case (.vhdl, .target): (title, confirm) = ("VHDL Declarations", "Go to Declaration")
                case (_, .target): (title, confirm) = ("CSS Custom Property Declarations", "Go to Declaration")
                case (_, .references): (title, confirm) = ("CSS Custom Property References", "Go to Reference")
                }
                let note: String? = if hasMore { "Showing the first \(rows.count.formatted()) matches." }
                    else if language == .protobuf { "References in this draft. When imports are present, only absolute type names are checked." }
                    else if language == .dockerfile { "Literal FROM and COPY --from references in this draft." }
                    else { nil }
                return NativeChoiceSheet(title: title, heading: language == .html ? "#" + identifier : identifier, confirm: confirm,
                    rows: rows, note: note,
                    filterPrompt: rows.count > 8 ? "Filter matches" : nil)
            }
        }
    }

    @objc private func findYAMLAliases(_ sender: Any?) {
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

    private enum CallParameterChoice: Sendable {
        case declaration(Int, String), copy(String)
    }

    @objc private func showCallParameters(_ sender: Any?) {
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

    private func canFillCallArguments(for language: TextSyntaxLanguage) -> Bool {
        selectedSyntaxLanguage == language && !readOnlyPresentation && !documentWorking
            && canChooseNavigationTarget && surface.canFillArguments
    }

    private struct CallArgumentChoice: Sendable {
        let template: EditorArgumentTemplate
        let range: NSRange
    }

    @discardableResult
    private func updateCallArgumentMenu(_ item: NSMenuItem?) -> TextSyntaxLanguage? {
        guard let language = selectedSyntaxLanguage, EditorCallParameterQuery.supportsArgumentTemplates(language) else {
            item?.isHidden = true
            return nil
        }
        item?.isHidden = false
        item?.title = "Fill \(language.title) Call Arguments…"
        return language
    }

    @objc private func fillLanguageCallArguments(_ sender: Any?) {
        guard let language = updateCallArgumentMenu(sender as? NSMenuItem) else { return }
        fillCallArguments(for: language)
    }

    private func fillCallArguments(for language: TextSyntaxLanguage) {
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

    @objc private func findNameInCode(_ sender: Any?) {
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

    private var canRenameYAMLAnchor: Bool {
        selectedSyntaxLanguage == .yaml && !readOnlyPresentation && !documentWorking && canChooseNavigationTarget
            && surface.lineCommands.canPerform && surface.canFindYAMLAliases
    }

    @objc private func renameYAMLAnchor(_ sender: Any?) {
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
            let worker = Task.detached(priority: .userInitiated) { query.rename(cancelled: { Task.isCancelled }) }
            let plan = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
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

    @objc private func reviewYAMLAnchors(_ sender: Any?) {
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

    @objc private func completeLocalName(_ sender: Any?) {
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

    private struct ProjectNameMatch: Sendable {
        let entry: EditorDocumentOutline.Entry
        let source: EditorBufferIdentity
        let fileName: String
    }

    private var supportsProjectNameCompletion: Bool {
        selectedSyntaxLanguage.map(EditorDocumentOutline.declarationLanguages.contains) == true
    }

    private func projectCompletionOutline(in folder: URL, language: TextSyntaxLanguage) -> NativeTextEditorSurface.OutlinePresentation? {
        guard fileSidebar?.files?.projectFolder == folder, let outline = surface.currentOutlineForSymbols,
              outline.language == language else { return nil }
        return outline
    }

    @objc private func completeProjectName(_ sender: Any?) {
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

    @objc private func insertCodeSnippet(_ sender: Any?) {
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

    @objc private func insertPythonDocstring(_ sender: Any?) {
        guard let scope = surface.pythonDocstringScope() else { return }
        surface.lineCommands.performCurrent(.insertPythonDocstring(scope), generation: surface.generation)
    }

    private func chooseNavigationTarget<Value: Sendable>(in parent: NSWindow, using sheet: NativeChoiceSheet<Value>,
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
    @objc private func visitTextLocation(_ sender: NSMenuItem) {
        guard !closing, let direction = EditorJumpDirection(rawValue: sender.tag) else { return }
        EditorDocumentNavigation.shared.visit(direction, from: self)
    }
    @objc private func visitUnsavedChange(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let direction = EditorJumpDirection(rawValue: sender.tag),
              let line = surface.unsavedChangeLine(toward: direction) else { return }
        surface.goToLine(line, generation: surface.generation)
    }
    @objc private func reviewSelectedUnsavedLine(_ sender: Any?) {
        if let line = surface.selectedUnsavedLine { _ = reviewUnsavedLine(line) }
    }

    @objc private func chooseUnsavedChange(_ sender: Any?) {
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

    private func reviewUnsavedLine(_ line: Int) -> Bool {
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

    private func showContextPopover(_ content: NSViewController, relativeTo rect: NSRect, in anchor: NSView,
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

    private func closeContextPopover() {
        let previous = contextPopover
        contextPopover = nil
        previous?.close()
    }

    func popoverDidClose(_ notification: Notification) {
        if notification.object as? NSPopover === contextPopover { contextPopover = nil }
    }
    private func conflictDestination(toward direction: EditorJumpDirection) -> Int? {
        guard !closing, surface.lineCommands.canNavigate, surface.canGoToLine else { return nil }
        return surface.conflictMarkers?.destination(from: surface.textView.selectedRange().location, toward: direction)
    }
    @objc private func visitConflictMarker(_ sender: NSMenuItem) {
        guard let direction = EditorJumpDirection(rawValue: sender.tag), let offset = conflictDestination(toward: direction) else { return }
        surface.goToTextOffset(offset, generation: surface.generation)
    }
    @objc private func resolveConflictMarker(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let choice = EditorConflictMarkers.Resolution(rawValue: sender.tag) else { return }
        surface.lineCommands.perform(.resolveConflict(choice))
    }
    private func navigateBrackets(_ operation: EditorBracketNavigation) {
        guard !closing, let language = selectedSyntaxLanguage, EditorBracketNavigation.supports(language) else { return }
        surface.lineCommands.perform(.navigateBrackets(operation, language))
    }
    private func cancelLineNavigation() { lineNavigation.cancel() }
    @objc private func toggleWrap(_ sender: Any?) { surface.setWrapping(wrapping.state == .on); onWrapping?() }
    private var documentPreviewFormat: EditorDocumentPreview.Format? {
        if selectedSyntaxLanguage == .xml, EditorXMLCheck.isPropertyListName(openSearchName) { return .propertyList }
        if selectedSyntaxLanguage == .json, (openSearchName as NSString).pathExtension.lowercased() == "ipynb" { return .notebook }
        return .init(selectedSyntaxLanguage)
    }

    private var supportsStringCatalogReview: Bool {
        selectedSyntaxLanguage == .json && (openSearchName as NSString).pathExtension.lowercased() == "xcstrings"
    }

    private var supportsTaskfileNavigation: Bool {
        selectedSyntaxLanguage == .yaml && EditorTaskfileNavigation.supports(filename: openSearchName)
    }

    private func updateTaskfileCommands(in menu: NSMenu?) {
        for title in ["Go to Task Definition", "Find Task Calls…", "Review Taskfile Tasks…"] {
            menu?.item(withTitle: title)?.isHidden = !supportsTaskfileNavigation
        }
    }

    @objc private func reviewTaskfileTasks(_ sender: NSMenuItem) {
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

    @objc private func reviewSystemdRelationships(_ sender: NSMenuItem) {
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

    private func reviewDraftSource<Result: Sendable>(in parent: NSWindow,
            prepare: @escaping @Sendable (String) throws -> Result,
            makeChoice: @escaping (NativeTextEditorWindow, Result) -> NativeChoiceSheet<Int>?) {
        reviewDraftChoice(in: parent, prepare: prepare, makeChoice: makeChoice) { editor, offset, generation in
            editor.surface.goToTextOffset(offset, generation: generation)
        }
    }

    private func reviewDraftChoice<Result: Sendable, Value: Sendable>(in parent: NSWindow,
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

    @objc private func reviewMarkdownLinks(_ sender: NSMenuItem) {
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

    @objc private func reviewStringCatalog(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let parent = window else { return }
        reviewDraftSource(in: parent, prepare: { try LocalStringCatalogReview.read($0) }) { editor, result in
            switch result {
            case .invalid(let issue): editor.reportNavigation("Check the JSON on line \(issue.line.formatted()) before reviewing the catalog.")
            case .unsupported: editor.reportNavigation("This draft does not use the recognized String Catalog 1.0 structure.")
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

    private static func catalogRowDetails(_ row: LocalStringCatalogReview.Row) -> String {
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

    @objc private func toggleDocumentPreview(_ sender: Any?) {
        guard !closing, documentPreviewFormat != nil, window?.isKeyWindow == true,
              window?.attachedSheet == nil, !surface.textView.hasMarkedText() else { return }
        if documentViewport?.preview != nil { hideDocumentPreview(refresh: true, animated: true); return }
        showDocumentPreview(animated: true)
    }

    func showInitialReadOnlyPreview() {
        guard readOnlyPresentation else { return }
        showDocumentPreview(animated: false)
    }

    private func showDocumentPreview(animated: Bool) {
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

    private var canRevealSourceInPreview: Bool {
        !closing && navigationChoice == nil && window?.isKeyWindow == true && window?.attachedSheet == nil
            && surface.canGoToLine && surface.textView.selectedRanges.count == 1
            && (window?.firstResponder as? NSTextView)?.hasMarkedText() != true
            && documentViewport?.preview?.canNavigate == true
    }

    @objc private func revealSourceInPreview(_ sender: Any?) {
        guard canRevealSourceInPreview, let preview = documentViewport?.preview else { return }
        let offset = surface.textView.selectedRange().location
        guard let cursor = surface.lineIndex?.location(at: offset) else { return }
        guard preview.reveal(sourceLine: cursor.line, sourceOffset: offset, generation: surface.generation) else {
            if preview.format == .notebook { reportNavigation("Place the cursor inside a notebook cell to show its source in Preview.") }
            return
        }
        window?.makeFirstResponder(preview.focusTarget)
    }

    @objc private func goToPreviewSource(_ sender: Any?) {
        guard canNavigateEditorAreas else { return }
        documentViewport?.preview?.goToSelectedSource()
    }

    @objc private func copyStyledPreviewText(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let pane = documentViewport?.preview else { return }
        reportNavigation(pane.copyStyledText(to: .general) ? "Copied styled preview text." : "Could not copy the styled selection.")
    }

    @objc private func discloseStructureBranches(_ sender: NSMenuItem) {
        guard validateUserInterfaceItem(sender), let action = EditorStructureOutline.Disclosure(rawValue: sender.tag) else { return }
        documentViewport?.preview?.structure?.changeDisclosure(action)
    }

    @objc private func togglePreviewFollow(_ sender: Any?) {
        guard !closing, documentViewport?.preview != nil, window?.isKeyWindow == true,
              window?.attachedSheet == nil, !surface.textView.hasMarkedText() else {
            (sender as? NSButton)?.state = previewFollowsSource ? .on : .off
            return
        }
        previewFollowsSource.toggle()
        updatePreviewFollow()
    }

    private func updatePreviewFollow() {
        documentViewport?.preview?.setFollowsSource(previewFollowsSource)
        surface.onViewportChanged = nil
        if previewFollowsSource {
            surface.onViewportChanged = { [weak self] in self?.scrollSourceIntoPreview() }
            scrollSourceIntoPreview()
        }
    }

    private func scrollSourceIntoPreview() {
        guard previewFollowsSource, !closing, window?.attachedSheet == nil,
              let pane = documentViewport?.preview, pane.canNavigate, !surface.textView.hasMarkedText(),
              surface.presentedGeneration == surface.generation, let line = surface.scrollAnchor()?.line else { return }
        pane.follow(sourceLine: line + 1, sourceOffset: surface.lineIndex?.start(ofLine: line + 1),
                    generation: surface.generation)
    }

    private func replaceDocumentPreview(with next: EditorDocumentPreviewPane?, animated: Bool) {
        guard let viewport = documentViewport else { return }
        if let preview = viewport.preview, let focused = window?.firstResponder as? NSView, focused.isDescendant(of: preview) {
            window?.makeFirstResponder(surface.textView)
        }
        viewport.install(next, animated: animated)
    }

    private func hideDocumentPreview(refresh: Bool, animated: Bool = false) {
        guard documentViewport?.preview != nil else { return }
        surface.documentPreview = nil
        surface.onViewportChanged = nil
        replaceDocumentPreview(with: nil, animated: animated)
        updateDocumentPreviewButton(shown: false)
        window?.recalculateKeyViewLoop()
        if refresh { surface.onPresentationOptionsChanged?() }
    }

    private func updateDocumentPreviewButton(shown: Bool) {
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

    private func updateEditorFocusItems(in view: NSMenu, showsPreview: Bool) {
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

    @objc private func changeLanguage(_ sender: Any?) {
        let values = TextSyntaxLanguage.allCases
        guard values.indices.contains(language.indexOfSelectedItem) else { return }
        closeContextPopover()
        surface.setEditingLanguage(values[language.indexOfSelectedItem])
        updateLanguageCommands()
        onLanguage?(values[language.indexOfSelectedItem])
    }
}

@MainActor private final class EditorSchemaDetails: NSViewController {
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
