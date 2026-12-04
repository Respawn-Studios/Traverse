import AppKit
@_spi(ApplicationOwnership) import ArchiveStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage
import QuickLookUI

protocol InlinePreviewSelectionReading: Sendable {
    func prepareInlinePreview(_ entry: FileEntry, asSourceText: Bool, retaining lifetime: (any Sendable)?) async throws -> InlineFilePreview
}

extension LocalFileSystem: InlinePreviewSelectionReading {}

@MainActor
private final class InlinePreviewSurface: NSView {
    weak var retryFocusOwner: BrowserViewController?
    override var acceptsFirstResponder: Bool { retryFocusOwner != nil }
}

@MainActor
final class BrowserInlinePreviewController {
    private let surface = InlinePreviewSurface()
    var view: NSView { surface }
    private(set) var isEnabled = false
    private(set) var state = State.disabled {
        didSet {
            if state != .preparing { cancelActivityFeedback(); deferredLocalCopy = nil }
        }
    }
    enum State: Equatable { case disabled, empty, preparing, metadataOnly, previewing }
    private let title = label("Preview", size: 14, weight: .semibold)
    private let details = NSTextField(wrappingLabelWithString: "")
    private let explanation = NSTextField(wrappingLabelWithString: "Enable Preview to inspect the active selection.")
    private let followupButton = BrowserKeyboardButton(frame: .zero)
    private let finderButton = BrowserKeyboardButton(frame: .zero)
    private let olderTextButton = BrowserKeyboardButton(frame: .zero)
    private let rendererHost = NSView()
    private let readerOverride: (any InlinePreviewSelectionReading)?
    private var renderer: QLPreviewView?
    private var rasterView: RasterPreviewView?
    private let rasterSnapshots = CloudRasterPresentation()
    private var sourceView: TextPreviewView?
    private var preparation: Task<Void, Never>?
    private var activityFeedback: Task<Void, Never>?
    private var reading: Task<PreparedRead, Error>?
    private var desired: Request?
    private var followup: (action: Followup, request: Request)?
    private var finderHandoff: (item: InlineOnlineFile, request: Request, submitted: Bool)?
    private var olderICloudText: (item: InlineOnlineFile, document: TextDocumentValue)?
    private var iCloudTextComparison: (capture: EditorComparisonCapture, request: Request)?
    private var availabilityCaption: (request: Request, text: String)?
    private var deferredLocalCopy: DeferredLocalCopy?
    private var chooserFocusRevision = UUID()
    private var revision = UUID()
    private var access: FileAccessLifetimes?
    private var context: Context?

    private struct Context: Equatable {
        let browser: ObjectIdentifier
        let tab: UUID
        let visit: UUID
        let presentation: UUID
        var entry: FileEntry
    }
    private struct DeferredLocalCopy {
        let revision: UUID
        weak var window: NSWindow?
        weak var responder: NSResponder?
    }
    private struct Request {
        enum Intent {
            case preview
            case download(InlineOnlineFile)
            case checkAvailability(InlineOnlineFile, submitted: Bool)
            case olderText(InlineOnlineFile)
        }
        weak var browser: BrowserViewController?
        var context: Context
        let revision: UUID
        let intent: Intent
    }
    private enum Followup {
        case reveal, retry, refreshFolder, download(InlineOnlineFile), checkAvailability(InlineOnlineFile, submitted: Bool = false)
        case edit(LocalTextOpenSelection)
        case editCopy(LocalTextPreviewCopySource, TextDocumentValue)
        case viewPDFPages(CloudRasterSnapshot)

        var title: String {
            switch self {
            case .reveal: "Reveal in Finder"
            case .retry: "Retry Preview"
            case .refreshFolder: "Refresh Folder"
            case .download(let item): item.downloadAction == .latestVersion ? "Get Latest Version" : "Download from iCloud"
            case .checkAvailability(_, let submitted): submitted ? "Check Download" : "Check Availability"
            case .edit: "Edit in Traverse"
            case .editCopy(let source, _): source.convertedPropertyList == nil ? "Edit a Local Copy…" : "Edit an XML Copy…"
            case .viewPDFPages: "View PDF Pages…"
            }
        }
        var identifier: String {
            switch self {
            case .reveal: "preview-reveal-online-item"
            case .retry: "preview-retry"
            case .refreshFolder: "preview-refresh-folder"
            case .download: "preview-icloud-download"
            case .checkAvailability(_, let submitted): submitted ? "preview-icloud-check" : "preview-check-availability"
            case .edit: "preview-edit-source"
            case .editCopy(let source, _): source.convertedPropertyList == nil ? "preview-edit-local-copy" : "preview-edit-xml-copy"
            case .viewPDFPages: "preview-view-pdf-pages"
            }
        }
    }
    private enum PreparedRead: Sendable {
        case preview(InlineFilePreview, tokens: [TextSyntaxToken] = [], availableEntry: FileEntry? = nil)
        case olderText(InlineOnlineFile, TextDocumentValue, tokens: [TextSyntaxToken])
        case observeAvailability(InlineOnlineFile, submitted: Bool = false), stillUnavailable
    }

    init(reader: (any InlinePreviewSelectionReading)? = nil) {
        readerOverride = reader
        InterfaceMetrics.setFont(details, base: .systemFont(ofSize: 11))
        details.textColor = .secondaryLabelColor
        InterfaceMetrics.setFont(explanation, base: .systemFont(ofSize: 12))
        explanation.textColor = .secondaryLabelColor
        explanation.setAccessibilityIdentifier("inline-preview-status")
        for button in [followupButton, olderTextButton, finderButton] {
            InterfaceMetrics.setFont(button, base: .systemFont(ofSize: 12))
            button.bezelStyle = .rounded
            button.isHidden = true
            button.target = self
            button.action = #selector(performFollowup(_:))
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        finderButton.title = Followup.reveal.title
        finderButton.setAccessibilityIdentifier("preview-finder-download")
        let information = NSStackView(views: [explanation, followupButton, olderTextButton, finderButton])
        information.orientation = .vertical; information.alignment = .leading; information.spacing = 8
        view.setAccessibilityLabel("Active pane preview")
        for child in [title, details, information, rendererHost] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            title.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            title.topAnchor.constraint(equalTo: view.topAnchor, constant: 14),
            details.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            details.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            details.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8),
            information.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            information.trailingAnchor.constraint(equalTo: title.trailingAnchor),
            information.topAnchor.constraint(equalTo: details.bottomAnchor, constant: 10),
            explanation.widthAnchor.constraint(equalTo: information.widthAnchor),
            followupButton.widthAnchor.constraint(lessThanOrEqualTo: information.widthAnchor),
            finderButton.widthAnchor.constraint(lessThanOrEqualTo: information.widthAnchor),
            olderTextButton.widthAnchor.constraint(lessThanOrEqualTo: information.widthAnchor),
            rendererHost.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            rendererHost.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            rendererHost.topAnchor.constraint(equalTo: information.bottomAnchor, constant: 10),
            rendererHost.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8)
        ])
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        endSession()
    }

    var keyboardFocusTarget: NSView? { keyboardFocusTargets.first }

    var keyboardFocusTargets: [NSView] {
        guard isEnabled, !view.isHiddenOrHasHiddenAncestor else { return [] }
        let actions = [followupButton, olderTextButton, finderButton].filter(\.acceptsFirstResponder)
        if let sourceView { return [sourceView.textView] + actions }
        if let raster = rasterView?.keyboardFocusTarget { return [raster] + actions }
        if !actions.isEmpty { return actions }
        if state == .preparing && surface.acceptsFirstResponder { return [surface] }
        guard let renderer else { return [] }
        // Embedded Quick Look can expose a native key view beneath its root.
        var pending: [NSView] = [renderer]
        while let candidate = pending.popLast() {
            guard !candidate.isHidden else { continue }
            if candidate.acceptsFirstResponder && candidate.canBecomeKeyView { return [candidate] }
            pending.append(contentsOf: candidate.subviews.reversed())
        }
        return []
    }

    func ownsKeyboardFocus(_ responder: NSResponder?) -> Bool {
        guard isEnabled, !view.isHiddenOrHasHiddenAncestor, let control = responder as? NSView else { return false }
        return control === view || control.isDescendant(of: view)
    }

    private var focusedSource: TextPreviewView? {
        guard state == .previewing, let sourceView, let window = view.window, window.attachedSheet == nil,
              let responder = window.firstResponder as? NSView, ownsKeyboardFocus(responder),
              responder.isDescendant(of: sourceView), (responder as? NSTextView)?.hasMarkedText() != true else { return nil }
        return sourceView
    }

    var canFindFocusedSource: Bool { focusedSource != nil }
    func findInFocusedSource() { focusedSource?.showFindInterface() }

    func selectedFileAvailabilityCaption(in browser: BrowserViewController) -> String? {
        guard browser.isActiveCommandPane, let caption = availabilityCaption, caption.request.browser === browser,
              isCurrent(caption.request.context, token: caption.request.revision, browser: browser) else { return nil }
        return caption.text
    }

    private func showAvailabilityCaption(_ message: String, for request: Request, iCloud: Bool) {
        guard let browser = request.browser, browser.isActiveCommandPane,
              isCurrent(request.context, token: request.revision, browser: browser) else { return }
        let caption = (iCloud ? "iCloud" : "Selected item") + " · " + message
        guard availabilityCaption?.request.context != request.context || availabilityCaption?.text != caption else { return }
        availabilityCaption = (request, caption)
        browser.updateLocalStatusContext()
    }

    func updateSelection(from browser: BrowserViewController, keepingFocus: Bool = false) {
        guard isEnabled else { return }
        let selected = browser.orderedSelectedURLs(upTo: 2)
        guard !browser.isBrowserSuspended, !browser.isMetadataAccessQualification, !browser.isLoading,
              selected.count == 1, let url = selected.first, let row = browser.rowsByURL[url],
              browser.displayedEntries.indices.contains(row) else {
            endSession()
            return
        }
        let entry = browser.displayedEntries[row]
        let next = Context(browser: ObjectIdentifier(browser), tab: browser.activeID, visit: browser.sessionID,
                           presentation: browser.filePresentationID, entry: entry)
        guard next != context else { return }
        prepare(next, from: browser, keepRetryFocus: keepingFocus)
    }

    func displayedRowsDidChange(in browser: BrowserViewController) {
        guard let previous = context, previous.browser == ObjectIdentifier(browser), !browser.isLoading else { return }
        let hadFocus = ownsKeyboardFocus(view.window?.firstResponder)
        if previous.visit != browser.sessionID {
            guard browser.loadError == nil, browser.activeID == previous.tab, browser.filePresentationID == previous.presentation,
                  browser.orderedSelectedURLs(upTo: 2) == [previous.entry.url] else {
                endSession()
                return
            }
        }
        updateSelection(from: browser, keepingFocus: hadFocus)
        if state == .empty && hadFocus { browser.focusBrowserContent() }
    }

    /// Explicit Refresh can renew the already-selected item from the new rows.
    /// Retire its body, actions and access while that listing is in flight.
    func folderWillRefresh(from browser: BrowserViewController) {
        guard let previous = context, isCurrent(previous, token: revision, browser: browser) else {
            endSession(); return
        }
        if ownsKeyboardFocus(view.window?.firstResponder) { holdFocus(for: browser) }
        releaseResources()
        context = previous
        explanation.stringValue = " "
        state = .preparing
    }

    private func holdFocus(for browser: BrowserViewController) {
        guard let window = view.window else { return }
        surface.retryFocusOwner = browser
        if window.firstResponder === surface { return }
        if !window.makeFirstResponder(surface) || window.firstResponder !== surface {
            surface.retryFocusOwner = nil
        }
    }

    private func prepare(_ next: Context, from browser: BrowserViewController, keepRetryFocus: Bool = false,
                         intent: Request.Intent = .preview) {
        if keepRetryFocus { holdFocus(for: browser) }
        else { finishRetryFocus() }
        let retained: (item: InlineOnlineFile, document: TextDocumentValue)? = switch intent {
        case .download(let item), .checkAvailability(let item, _):
            context == next && olderICloudText?.item.refersToSameICloudFile(as: item) == true ? olderICloudText : nil
        default: nil
        }
        releaseResources()
        olderICloudText = retained
        context = next
        let entry = next.entry
        title.stringValue = entry.name
        title.toolTip = entry.name
        showDetails(for: entry, byteCount: entry.byteCount)
        if browser.metadataSearch.showsChosenCloudResults {
            explanation.stringValue = "Open this result to show it in its checked cloud folder."
            state = .metadataOnly
            finishRetryFocus()
            return
        }
        if case .preview = intent, entry.kind == .file, !entry.hasListedFileIdentity {
            explanation.stringValue = "Refresh this folder or run Search again before previewing this file."
            state = .metadataOnly
            finishRetryFocus()
            return
        }
        let activityMessage = switch intent {
        case .preview: "Preparing preview…"
        case .download: "Requesting download from iCloud…"
        case .checkAvailability(let item, _):
            item.isICloud ? "Checking the iCloud download…" : "Checking whether this file is available…"
        case .olderText: "Checking the downloaded copy…"
        }
        // Reserve one caption line while the current request is still brief.
        explanation.stringValue = " "
        state = .preparing
        let token = revision
        desired = .init(browser: browser, context: next, revision: token, intent: intent)
        activityFeedback = InterfaceFeedback.schedule(at: .now + InterfaceFeedback.briefDelay) { [weak self, weak browser] in
            guard let self, let browser, state == .preparing, isCurrent(next, token: token, browser: browser) else { return }
            activityFeedback = nil
            explanation.stringValue = activityMessage
        }
        if preparation == nil {
            // Ownership ends at actual return, not when cancellation is requested.
            // Selection storms retain one latest request behind this one owner.
            preparation = Task { [self] in await prepareLoop() }
        }
    }

    private func prepareLoop() async {
        defer { reading = nil; preparation = nil }
        while isEnabled, let request = desired {
            desired = nil
            // Debounce before acquiring access or queuing native metadata work.
            do { try await Task.sleep(for: .milliseconds(120)) } catch { continue }
            guard let browser = request.browser, isCurrent(request.context, token: request.revision, browser: browser) else { continue }
            let entry = request.context.entry
            let lifetime = await browser.accessLifetime(for: [entry.url])
            guard isCurrent(request.context, token: request.revision, browser: browser) else { continue }
            let reader = readerOverride ?? browser.fileSystem
            let showsSyncedRaster = InlineFilePreview.supportsSyncedDriveRaster(entry)
            let syncedDrive = browser.currentSyncedDrive.flatMap { drive in
                entry.kind == .file && !browser.metadataSearch.isShowingResults
                    && entry.url.deletingLastPathComponent().path.utf8.elementsEqual(drive.folder.url.path.utf8)
                    && (drive.connection.drive == .iCloud || showsSyncedRaster || browser.isCloudTextPreviewCandidate(entry)) ? drive : nil
            }
            let usesICloudDrive = syncedDrive?.connection.drive == .iCloud
            let chosenFolder: (url: URL, observation: CloudFolderObservation?)? = if let syncedDrive {
                (syncedDrive.folder.url, syncedDrive.folder)
            } else if entry.kind == .file && !entry.isDataless {
                browser.chosenCloudFolder(containing: entry.url)
            } else { nil }
            let sourceName = chosenFolder == nil ? ArchiveFilename.standaloneCompression(for: entry.name)?.name ?? entry.name : entry.name
            let language = EditorOpeningSupport.inlineSourceLanguage(forFilename: sourceName)
            let detectsLanguage = chosenFolder == nil && browser.settings.editorPreferences.canDetectLanguage(forFilename: sourceName)
            let task = Task<PreparedRead, Error> {
                switch request.intent {
                case .download(let item):
                    let submitted = try await browser.fileSystem.submitICloudDownload(item, retaining: lifetime)
                    return .observeAvailability(item, submitted: submitted)
                case .checkAvailability(let item, let submitted): return .observeAvailability(item, submitted: submitted)
                case .olderText(let item):
                    let text = try await browser.fileSystem.prepareOlderICloudTextPreview(entry, selection: item, retaining: lifetime)
                    return .olderText(item, text, tokens: try await Self.colorSource(text.text, language: language))
                case .preview:
                    let preview: InlineFilePreview
                    if let chosenFolder {
                        if let folder = chosenFolder.observation {
                            if usesICloudDrive {
                                preview = try await browser.fileSystem.prepareICloudDrivePreview(entry,
                                    asSourceText: language != nil, in: folder, retaining: lifetime)
                            } else if syncedDrive != nil, showsSyncedRaster {
                                preview = try await browser.fileSystem.prepareSyncedDriveRasterPreview(entry, in: folder, retaining: lifetime)
                            } else {
                                preview = try await browser.fileSystem.prepareChosenCloudTextPreview(entry,
                                    asSourceText: language != nil, in: folder, offersLocalCopy: browser.offersChosenCloudLocalCopy,
                                    retaining: lifetime)
                            }
                        } else {
                            preview = .metadataOnly("Choose this cloud folder again to check its available files.")
                        }
                    } else {
                        preview = try await reader.prepareInlinePreview(entry, asSourceText: language != nil, retaining: lifetime)
                    }
                    if case .onlineOnly(let item?) = preview, item.isICloud, !item.canRequest { return .observeAvailability(item) }
                    return try await Self.colorPreview(preview, language: language, detectsLanguage: detectsLanguage)
                }
            }
            reading = task
            defer {
                if surface.retryFocusOwner === browser && isCurrent(request.context, token: request.revision, browser: browser) {
                    finishRetryFocus(to: keyboardFocusTarget)
                }
            }
            do {
                let prepared = try await task.value
                guard isCurrent(request.context, token: request.revision, browser: browser) else { continue }
                if case .preview = request.intent, let chosenFolder {
                    let stillBound: Bool
                    if let syncedDrive {
                        let current = browser.currentSyncedDrive
                        stillBound = current?.folder == syncedDrive.folder
                            && current?.connection.matches(syncedDrive.connection) == true
                    } else {
                        let current = browser.chosenCloudFolder(containing: entry.url)
                        stillBound = current?.url == chosenFolder.url && current?.observation == chosenFolder.observation
                    }
                    guard browser.isActiveCommandPane,
                          stillBound,
                          let row = browser.rowsByURL[entry.url], browser.displayedEntries.indices.contains(row),
                          browser.displayedEntries[row] == entry else {
                        endSession()
                        continue
                    }
                }
                switch prepared {
                case .preview(let preview, let tokens, _):
                    showPreview(preview, tokens: tokens, byteCount: nil, request: request, browser: browser, lifetime: lifetime)
                case .olderText(let item, let text, let tokens):
                    olderICloudText = (item, text)
                    showSource(text.text, tokens: tokens, caption: "Older iCloud copy · Read only", browser: browser)
                    showAvailabilityCaption("Older copy available", for: request, iCloud: true)
                    offer(.download(item), for: request)
                case .observeAvailability(let item, let submitted):
                    await observeAvailability(item, submitted: submitted, request: request, browser: browser,
                                              lifetime: lifetime, language: language)
                case .stillUnavailable: break
                }
            } catch {
                guard isCurrent(request.context, token: request.revision, browser: browser) else { continue }
                switch request.intent {
                case .preview:
                    if syncedDrive != nil {
                        explanation.stringValue = "This file could not be confirmed. Refresh and select it again. If the drive is unavailable, reopen it from Locations."
                    } else if chosenFolder != nil {
                        explanation.stringValue = "This cloud selection could not be confirmed. Right-click Locations, choose Open Cloud Folder, then select the file again."
                    } else {
                        explanation.stringValue = "This preview could not be prepared."
                        offer(.retry, for: request)
                    }
                case .download(let item), .checkAvailability(let item, _):
                    showAvailabilityFailure(error, item: item, for: request)
                case .olderText(let item):
                    explanation.stringValue = error is TextDocumentFailure ? "The older copy could not be shown as UTF-8 text."
                        : "The older copy could not be confirmed. Check iCloud availability again."
                    offer(.checkAvailability(item), for: request, showFinder: true)
                }
                state = .metadataOnly
            }
            reading = nil
        }
    }

    private static func colorPreview(_ preview: InlineFilePreview, language: TextSyntaxLanguage?, detectsLanguage: Bool = false,
                                     availableEntry: FileEntry? = nil) async throws -> PreparedRead {
        let (text, syntaxLanguage): (String, TextSyntaxLanguage?)
        switch preview {
        case .sourceText(let document, _, _): (text, syntaxLanguage) = (document.text, language)
        case .binaryPropertyList(let xml, _): (text, syntaxLanguage) = (xml, .xml)
        default: return .preview(preview, availableEntry: availableEntry)
        }
        return .preview(preview, tokens: try await colorSource(text, language: syntaxLanguage, detectsLanguage: detectsLanguage),
                        availableEntry: availableEntry)
    }

    private static func colorSource(_ text: String, language: TextSyntaxLanguage?, detectsLanguage: Bool = false) async throws -> [TextSyntaxToken] {
        guard language != .plain && (language != nil || detectsLanguage) else { return [] }
        let color = Task.detached(priority: .userInitiated) { () -> TextSyntaxResult? in
            guard let syntaxLanguage = language ?? TextSyntaxLanguage.detected(in: text, cancelled: { Task.isCancelled }) else { return nil }
            return TextSyntax.color(text, language: syntaxLanguage, cancelled: { Task.isCancelled })
        }
        let syntax = await withTaskCancellationHandler { await color.value } onCancel: { color.cancel() }
        try Task.checkCancellation()
        return if case .tokens(let tokens)? = syntax, tokens.count <= 8_192 { tokens } else { [] }
    }

    private func showDetails(for entry: FileEntry, byteCount: Int64?) {
        let kind = entry.kind == .file ? (entry.filenameExtension?.uppercased().appending(" file") ?? "File") : entry.kind.rawValue.capitalized
        details.stringValue = kind + " · " + (byteCount.map { FileSizeText.string($0) } ?? "Size unavailable")
    }

    private func showPreview(_ preview: InlineFilePreview, tokens: [TextSyntaxToken], byteCount: Int64?, request: Request,
                             browser: BrowserViewController, lifetime: FileAccessLifetimes) {
        let entry = request.context.entry
        if let byteCount { showDetails(for: entry, byteCount: byteCount) }
        switch preview {
        case .onlineOnly(let download?) where download.canRequest:
            showAvailabilityCaption(download.downloadAction == .latestVersion ? "Older copy available" : "Online only",
                                    for: request, iCloud: true)
            explanation.stringValue = download.downloadAction == .latestVersion
                ? "An older copy is on this Mac. Get the latest version from iCloud to preview it here."
                : "This file is in iCloud. Download it to preview it here."
            offer(.download(download), for: request, showFinder: true)
            olderTextButton.title = "Preview Older Text"
            olderTextButton.setAccessibilityIdentifier("preview-older-icloud-text")
            olderTextButton.isHidden = !download.canPreviewOlderText || !(entry.filenameExtension?.lowercased() == "txt"
                || EditorOpeningSupport.inlineSourceLanguage(forFilename: entry.name) != nil)
            state = .metadataOnly
        case .onlineOnly(let item?):
            showAvailabilityCaption("Online only", for: request, iCloud: item.isICloud)
            explanation.stringValue = "Make this file available in Finder, then check here."
            offer(.checkAvailability(item), for: request, showFinder: true)
            state = .metadataOnly
        case .onlineOnly(nil):
            showAvailabilityCaption("Online only", for: request, iCloud: false)
            explanation.stringValue = "This file is online only. Use Finder to manage its download."
            offer(.reveal, for: request)
            state = .metadataOnly
        case .metadataOnly(let reason):
            explanation.stringValue = reason
            state = .metadataOnly
        case .raster(let preview):
            showRaster(preview, named: entry.name)
        case .syncedDriveRaster(let snapshot):
            showRaster(snapshot.raster, named: entry.name)
            if snapshot.pdf != nil { offer(.viewPDFPages(snapshot), for: request) }
        case .embeddedDocumentThumbnail(let image):
            showRaster(image, named: entry.name, caption: "Embedded document thumbnail")
        case .binaryPropertyList(let xml, let copy):
            showSource(xml, tokens: tokens, caption: "Binary property list · XML preview", browser: browser)
            if let copy, let document = copy.convertedPropertyList, editorWindow(for: browser) != nil {
                offer(.editCopy(copy, document), for: request)
            }
        case .sourceText(let document, let editingSelection, let copySelection):
            let deferred = deferredLocalCopy
            showSource(document.text, tokens: tokens, caption: "Source text", browser: browser)
            if editorWindow(for: browser) != nil {
                if let editingSelection { offer(.edit(editingSelection), for: request) }
                else if let copySelection {
                    offer(.editCopy(copySelection, document), for: request)
                    if let deferred, deferred.revision == request.revision, let window = deferred.window,
                       window === view.window, let responder = deferred.responder, window.firstResponder === responder {
                        editText(from: browser)
                    }
                }
            }
        case .nativeQuickLook:
            guard let preview = QLPreviewView(frame: rendererHost.bounds, style: .compact) else {
                explanation.stringValue = "The native preview renderer is unavailable."
                state = .metadataOnly
                return
            }
            access = lifetime
            preview.autostarts = false
            preview.shouldCloseWithWindow = false
            renderer = preview
            pin(preview, inside: rendererHost)
            explanation.stringValue = "Native Quick Look preview"
            state = .previewing
            preview.previewItem = entry.url as NSURL
        }
    }

    private func showSource(_ text: String, tokens: [TextSyntaxToken], caption: String, browser: BrowserViewController) {
        let preferences = browser.settings.editorPreferences
        let source = TextPreviewView(accessibilityLabel: "Read-only \(caption)", fontFamily: preferences.fontFamily)
        sourceView = source
        pin(source, inside: rendererHost)
        source.setWrapping(preferences.wrapsLines)
        source.show(text, tokens: tokens, palette: preferences.palette)
        explanation.stringValue = caption
        state = .previewing
    }

    private func observeAvailability(_ item: InlineOnlineFile, submitted: Bool, request: Request, browser: BrowserViewController,
                                     lifetime: FileAccessLifetimes, language: TextSyntaxLanguage?) async {
        explanation.stringValue = if submitted { "Download requested from iCloud." }
            else if item.isICloud { "Checking iCloud availability…" }
            else { "Checking whether this file is available…" }
        showAvailabilityCaption(submitted ? "Download requested" : "Checking availability…", for: request, iCloud: item.isICloud)
        offer(.checkAvailability(item, submitted: submitted), for: request, showFinder: true)
        state = .metadataOnly
        finishRetryFocus(to: keyboardFocusTarget)
        let fileSystem = browser.fileSystem
        let task = Task<PreparedRead, Error> {
            for delay in CloudAvailabilityTiming.rechecks {
                try await Task.sleep(for: delay)
                let availability = try await fileSystem.observeInlinePreviewAvailability(request.context.entry, onlineFile: item,
                    asSourceText: language != nil, retaining: lifetime)
                guard isCurrent(request.context, token: request.revision, browser: browser) else { throw CancellationError() }
                switch availability {
                case .ready(let preview, let entry):
                    return try await Self.colorPreview(preview, language: language, availableEntry: entry)
                case .pending(let status, let download):
                    if !submitted, let download { return .preview(.onlineOnly(download)) }
                    let (message, caption) = switch status {
                    case .requested: ("iCloud has queued this download.", "Download queued")
                    case .downloading: ("Downloading from iCloud…", "Downloading…")
                    case .olderCopy: (submitted ? "An older copy is on this Mac. Waiting for iCloud to provide the latest version."
                        : "An older copy is on this Mac. Check again or reveal it in Finder.", "Older copy available")
                    case .onlineOnly: ("This file is still online only.", "Online only")
                    default: ("This file’s availability could not be confirmed. Check again or reveal it in Finder.", "Availability unconfirmed")
                    }
                    if explanation.stringValue != message { explanation.stringValue = message }
                    showAvailabilityCaption(caption, for: request, iCloud: item.isICloud)
                }
            }
            return .stillUnavailable
        }
        reading = task
        do {
            let outcome = try await task.value
            guard isCurrent(request.context, token: request.revision, browser: browser) else { return }
            if case .preview(let preview, let tokens, let entry) = outcome {
                let hadFocus = [followupButton, finderButton].contains { view.window?.firstResponder === $0 }
                followup = nil; followupButton.isHidden = true; finderButton.isHidden = true
                var current = request
                if let entry, browser.acceptAvailablePreviewEntry(entry, replacing: request.context.entry) {
                    current.context.entry = entry
                    context = current.context
                }
                showPreview(preview, tokens: tokens, byteCount: entry?.byteCount, request: current, browser: browser, lifetime: lifetime)
                if entry != nil {
                    showAvailabilityCaption("Available on this Mac", for: current, iCloud: item.isICloud)
                    if let older = olderICloudText, older.item.refersToSameICloudFile(as: item),
                       case .sourceText(let document, _, _) = preview, document.encoded != older.document.encoded {
                        let syntax = language ?? .plain
                        let capture = EditorComparisonCapture(documents: .init(left: older.document, right: document),
                                                              leftLanguage: syntax, rightLanguage: syntax)
                        iCloudTextComparison = (capture, current)
                        olderTextButton.title = "Compare Versions…"
                        olderTextButton.setAccessibilityIdentifier("preview-compare-icloud-text")
                        olderTextButton.isHidden = false
                    }
                    olderICloudText = nil
                }
                if hadFocus, let window = view.window {
                    if let target = keyboardFocusTarget, window.makeFirstResponder(target) { return }
                    browser.focusBrowserContent()
                }
            }
        } catch {
            guard isCurrent(request.context, token: request.revision, browser: browser) else { return }
            showAvailabilityFailure(error, item: item, for: request)
        }
    }

    private func showAvailabilityFailure(_ error: Error, item: InlineOnlineFile, for request: Request) {
        switch error as? InlineOnlineFile.ICloudDownloadFailure {
        case .requestRejected:
            showAvailabilityCaption("Download couldn’t start", for: request, iCloud: item.isICloud)
            explanation.stringValue = "iCloud could not start this download."
            offer(.retry, for: request, showFinder: true)
        case .downloadFailed:
            showAvailabilityCaption("Download failed", for: request, iCloud: item.isICloud)
            explanation.stringValue = "iCloud could not download this file."
            offer(.retry, for: request, showFinder: true)
        case nil:
            showAvailabilityCaption("Availability unconfirmed", for: request, iCloud: item.isICloud)
            if let browser = request.browser, canRefreshFolder(for: request, browser: browser) {
                explanation.stringValue = "This file changed or could not be checked. Refresh this folder to check its current listing."
                offer(.refreshFolder, for: request, showFinder: true)
            } else {
                let wasOnFinder = view.window?.firstResponder === finderButton
                explanation.stringValue = "This file changed or could not be checked. Find it again before opening it."
                offer(.reveal, for: request)
                if wasOnFinder { view.window?.makeFirstResponder(followupButton) }
            }
        }
    }

    private func canRefreshFolder(for request: Request, browser: BrowserViewController) -> Bool {
        guard !browser.metadataSearch.isShowingResults, let folder = browser.location.directoryURL else { return false }
        return folder.path.utf8.elementsEqual(request.context.entry.url.deletingLastPathComponent().path.utf8)
    }

    private func showRaster(_ pixels: CGImage, named name: String, caption: String) {
        let image = RasterPreviewView()
        image.setImageAccessibilityLabel(name)
        rasterView = image
        pin(image, inside: rendererHost)
        image.image = NSImage(cgImage: pixels, size: .zero)
        explanation.stringValue = caption
        state = .previewing
    }

    private func showRaster(_ preview: ArchiveImagePreview, named name: String) {
        let notes = [preview.showsFirstFrame ? "First image" : nil,
                     preview.isDownsampled ? "Reduced preview" : nil].compactMap { $0 }
        let dimensions = "\(preview.width.formatted()) × \(preview.height.formatted()) pixels"
        let description = preview.pdfPageCount.map { "Page 1 of \($0.formatted())" } ?? dimensions
        showRaster(preview.image, named: name, caption: ([description] + notes).joined(separator: " · "))
    }

    private func offer(_ action: Followup, for request: Request, showFinder: Bool = false) {
        followup = (action, request)
        followupButton.title = action.title
        followupButton.setAccessibilityIdentifier(action.identifier)
        followupButton.isHidden = false
        finderButton.isHidden = !showFinder
    }

    private func editorWindow(for browser: BrowserViewController) -> NSWindow? {
        guard LocalTextEditorFeature.ordinaryEnabled, !browser.isReadOnlyFileSession, !browser.isLoading,
              browser.isActiveCommandPane, browser.recoverableFileOperations != nil, browser.workspace?.isClosing != true,
              let window = view.window, window === browser.viewIfLoaded?.window, window.attachedSheet == nil else { return nil }
        return window
    }

    private func currentEditorAction(from browser: BrowserViewController) -> (Followup, Request, NSWindow)? {
        guard let (action, request) = followup, request.browser === browser,
              isCurrent(request.context, token: request.revision, browser: browser),
              let window = editorWindow(for: browser), window.isKeyWindow else { return nil }
        switch action {
        case .edit, .editCopy: return (action, request, window)
        default: return nil
        }
    }

    func canEditSource(from browser: BrowserViewController) -> Bool {
        if case .edit? = currentEditorAction(from: browser)?.0 { return true }
        return false
    }

    func canEditLocalCopy(from browser: BrowserViewController) -> Bool {
        if case .editCopy? = currentEditorAction(from: browser)?.0 { return true }
        return false
    }

    /// Consume an explicit command once, only if this same preview becomes
    /// eligible while the originating window and responder still own it.
    func editLocalCopyWhenReady(_ entry: FileEntry, from browser: BrowserViewController) {
        updateSelection(from: browser)
        if canEditLocalCopy(from: browser) { editText(from: browser); return }
        guard state == .preparing, let context, context.entry == entry,
              isCurrent(context, token: revision, browser: browser),
              let window = editorWindow(for: browser), window.isKeyWindow, let responder = window.firstResponder else { return }
        deferredLocalCopy = .init(revision: revision, window: window, responder: responder)
    }

    func windowLostFocus() {
        deferredLocalCopy = nil
        chooserFocusRevision = UUID()
    }

    func editText(from browser: BrowserViewController) {
        guard let (action, request, window) = currentEditorAction(from: browser) else { return }
        switch action {
        case .edit(let selection):
            ApplicationLocalTextEditors.shared.open(selection, from: browser, in: window) { [weak browser] message in
                browser?.status.stringValue = message
            }
        case .editCopy(let selection, let document):
            let focusRevision = chooserFocusRevision
            let responder = window.firstResponder
            ApplicationLocalTextEditors.shared.editLocalPreviewCopy(selection, reviewed: document, from: browser, in: window,
                mayPresentChooser: { [weak self, weak window, weak responder] in
                    guard let window, let responder else { return false }
                    return self?.chooserFocusRevision == focusRevision && window.isKeyWindow && window.firstResponder === responder
                }) { [weak self, weak browser] in
                guard let self, let browser else { return false }
                return self.isCurrent(request.context, token: request.revision, browser: browser)
            }
        default: break
        }
    }

    @objc private func performFollowup(_ sender: NSButton) {
        if sender === olderTextButton, let comparison = iCloudTextComparison {
            guard !olderTextButton.isHidden, let browser = comparison.request.browser,
                  isCurrent(comparison.request.context, token: comparison.request.revision, browser: browser),
                  browser.isActiveCommandPane, let window = view.window, window.isKeyWindow, window.attachedSheet == nil,
                  let workspace = browser.workspace, !workspace.isClosing else { return }
            let labels = EditorComparisonWindow.Labels(title: "Compare iCloud Text", source: comparison.request.context.entry.name,
                left: "Older downloaded copy", right: "Current downloaded copy",
                detail: "The two versions viewed in Preview.", refresh: nil)
            workspace.presentTextComparison(relativeTo: window, settings: browser.settings, labels: labels) {
                comparison.capture
            }
            return
        }
        guard let (action, request) = followup, let browser = request.browser,
              isCurrent(request.context, token: request.revision, browser: browser) else { return }
        let keepsFocus = view.window?.firstResponder === sender
        if sender === olderTextButton, !olderTextButton.isHidden, case .download(let item) = action {
            prepare(request.context, from: browser, keepRetryFocus: keepsFocus, intent: .olderText(item))
            return
        }
        if sender === finderButton, !finderButton.isHidden {
            let availability: (InlineOnlineFile, Bool)?
            switch action {
            case .download(let item): availability = (item, false)
            case .checkAvailability(let item, let submitted): availability = (item, submitted)
            default: availability = nil
            }
            if let (item, submitted) = availability {
                finderHandoff = (item, request, submitted)
                if preparation == nil {
                    explanation.stringValue = "Make this file available in Finder. Traverse checks it when you return."
                }
            }
            browser.revealInFinder(urls: [request.context.entry.url])
            return
        }
        guard sender === followupButton, !followupButton.isHidden else { return }
        switch action {
        case .reveal: browser.revealInFinder(sender)
        case .retry:
            prepare(request.context, from: browser, keepRetryFocus: keepsFocus)
        case .refreshFolder:
            guard canRefreshFolder(for: request, browser: browser) else { return }
            if keepsFocus { browser.focusBrowserContent() }
            browser.refresh(sender)
        case .download(let item):
            prepare(request.context, from: browser, keepRetryFocus: keepsFocus, intent: .download(item))
        case .checkAvailability(let item, let submitted):
            prepare(request.context, from: browser, keepRetryFocus: keepsFocus, intent: .checkAvailability(item, submitted: submitted))
        case .edit, .editCopy: editText(from: browser)
        case .viewPDFPages(let snapshot):
            guard let drive = browser.currentSyncedDrive?.connection.drive, let window = view.window else { return }
            rasterSnapshots.present(snapshot, named: request.context.entry.name, provider: drive.name, in: window, from: browser)
        }
    }

    func resumeFinderAvailability(in window: NSWindow, from browser: BrowserViewController) {
        guard let handoff = finderHandoff, handoff.request.browser === browser, view.window === window else { return }
        finderHandoff = nil
        guard window.isKeyWindow, window.attachedSheet == nil, browser.isActiveCommandPane,
              state == .metadataOnly, preparation == nil,
              isCurrent(handoff.request.context, token: handoff.request.revision, browser: browser) else { return }
        let keepsFocus = [finderButton, followupButton].contains { window.firstResponder === $0 }
        prepare(handoff.request.context, from: browser, keepRetryFocus: keepsFocus,
                intent: .checkAvailability(handoff.item, submitted: handoff.submitted))
    }

    private func finishRetryFocus(to target: NSView? = nil) {
        let owner = surface.retryFocusOwner
        surface.retryFocusOwner = nil
        // Only the responder parked in Preview follows the result. The user
        // can move to another control while the read is still pending.
        guard let window = view.window, window.firstResponder === view else { return }
        if let target, target !== view, target.window === window, window.makeFirstResponder(target),
           ownsKeyboardFocus(window.firstResponder) { return }
        if let owner, owner.viewIfLoaded?.window === window { owner.focusBrowserContent() }
        else { window.makeFirstResponder(nil) }
    }

    /// Release the current body renderer/access immediately. Enablement remains
    /// session-only so the next explicit active selection can prepare afresh.
    func endSession() {
        finishRetryFocus()
        releaseResources()
        title.stringValue = "Preview"
        title.toolTip = nil
        details.stringValue = ""
        explanation.stringValue = isEnabled ? "Select one file in the active pane." : "Enable Preview to inspect the active selection."
        state = isEnabled ? .empty : .disabled
    }

    private func releaseResources() {
        let captionOwner = availabilityCaption?.request.browser
        availabilityCaption = nil
        cancelActivityFeedback()
        revision = UUID()
        desired = nil
        followup = nil
        finderHandoff = nil
        olderICloudText = nil
        iCloudTextComparison = nil
        deferredLocalCopy = nil
        followupButton.isHidden = true
        finderButton.isHidden = true
        olderTextButton.isHidden = true
        reading?.cancel()
        context = nil
        // close() releases renderer state; a closed QLPreviewView is never reused.
        renderer?.previewItem = nil
        renderer?.close()
        renderer?.removeFromSuperview()
        renderer = nil
        rasterView?.removeFromSuperview()
        rasterView = nil
        rasterSnapshots.takeWindow()?.close()
        sourceView?.removeFromSuperview()
        sourceView = nil
        access = nil
        captionOwner?.updateLocalStatusContext()
    }

    private func cancelActivityFeedback() {
        activityFeedback?.cancel()
        activityFeedback = nil
    }

    private func isCurrent(_ expected: Context, token: UUID, browser: BrowserViewController) -> Bool {
        !Task.isCancelled && isEnabled && revision == token && context == expected
            && !browser.isBrowserSuspended && !browser.isMetadataAccessQualification
            && browser.activeID == expected.tab && browser.sessionID == expected.visit
            && browser.filePresentationID == expected.presentation && browser.orderedSelectedURLs(upTo: 2) == [expected.entry.url]
    }

    #if DEBUG
    var contextNameForVerification: String? { context?.entry.name }
    var hasReleasedSession: Bool {
        renderer == nil && rasterView == nil && sourceView == nil && preparation == nil && activityFeedback == nil
            && reading == nil && desired == nil && finderHandoff == nil && olderICloudText == nil && iCloudTextComparison == nil
            && availabilityCaption == nil && deferredLocalCopy == nil && access == nil && context == nil
    }
    var rendererAutostarts: Bool? { renderer?.autostarts }
    var renderedURL: URL? { renderer?.previewItem?.previewItemURL ?? nil }
    var renderedRasterSize: NSSize? { rasterView?.image?.size }
    var renderedStatusForVerification: String { explanation.stringValue }
    var followupButtonForVerification: NSButton? { followupButton.isHidden ? nil : followupButton }
    var rasterSnapshotWindowForVerification: NSWindow? { rasterSnapshots.verifiedWindow }
    var rasterMagnification: CGFloat? { rasterView?.magnification }
    var rasterFitsViewport: Bool { rasterView?.fitsWindow == true }
    #endif
}
