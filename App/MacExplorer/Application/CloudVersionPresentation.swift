import AppKit
import FileOperations

/// The shared sheet and comparison window receive display facts and snapshots.
/// Provider sessions retain the selection and version checks.
@MainActor final class CloudVersionPresentation {
    struct ReportedCount {
        let page: UUID
        let selection: UUID
        let count: Int
        let isIncomplete: Bool

        func caption(for page: UUID?, selection: UUID) -> String? {
            guard self.page == page, self.selection == selection else { return nil }
            if count == 0 { return isIncomplete ? "Version history incomplete" : "No earlier versions reported" }
            let summary = count == 1 ? "1 earlier version shown" : "\(count.formatted()) earlier versions shown"
            return isIncomplete ? summary + " · Partial history" : summary
        }
    }

    struct Row {
        let id: UUID
        let timestamp: Date
        let byteCount: Int64?
        let canOpen: Bool
        let canDownload: Bool
        var modifiedBy: String? = nil
        var storageClass: String? = nil
    }

    struct Choice: Sendable {
        enum Action: Sendable { case open, compare, download }
        let id: UUID
        var action: Action = .open
        var opensEditableDraft = false
        var makesEarlierVersionCurrent = false
    }

    enum Result: Sendable {
        case empty(isIncomplete: Bool)
        case snapshot(Date, TextDocumentValue)
        case comparison(Date, TextComparisonDocuments)
        case download(RecoverableOperationResult)
    }

    private var comparison: EditorComparisonWindow?

    func choose(provider: String, file: String, versions: [Row], isIncomplete: Bool, canCompare: Bool,
                canOpenMore: Bool, canDownload: Bool, canDraft: Bool = false, in window: NSWindow, whileCurrent current: () -> Bool,
                canMakeCurrent: ((UUID) -> Bool)? = nil, verification: ((NSView) -> Choice?)? = nil) async -> Choice? {
        let isText = EditorOpeningSupport.key(forFilename: file).map(EditorOpeningSupport.extensions.contains) == true
        let canOpenRow: (Choice) -> Bool = { choice in
            isText && versions.contains { $0.id == choice.id && $0.canOpen }
        }
        let canDownloadRow: (Choice) -> Bool = { choice in
            canDownload && versions.contains { $0.id == choice.id && $0.canDownload }
        }
        let hasText = isText && versions.contains(where: \.canOpen)
        let offersDraft = hasText && canDraft && canOpenMore
        let rows = versions.map { version in
            let date = version.timestamp.formatted(date: .abbreviated, time: .shortened)
            let open = version.canOpen && isText, download = version.canDownload && canDownload
            let detail = [version.modifiedBy, version.byteCount.map(FileSizeText.string), version.storageClass,
                open ? nil : download ? "Download only" : "Unavailable"]
                .compactMap { $0 }.joined(separator: " · ")
            return NativeChoiceSheet<Choice>.Row(title: date, detail: detail, value: .init(id: version.id), isEnabled: open || download)
        }
        typealias Button = NativeChoiceSheet<Choice>.Button
        let open = Button(title: "Open Version", isEnabled: canOpenMore, admits: canOpenRow) { choice, draft in
            .init(id: choice.id, opensEditableDraft: offersDraft && draft)
        }
        let compare: Button? = hasText && canCompare
            ? .init(title: "Compare to Current", identifier: provider.lowercased() + "-compare-current-version",
                admits: canOpenRow) { choice, _ in
                .init(id: choice.id, action: .compare)
            } : nil
        let download: Button? = canDownload && versions.contains(where: \.canDownload)
            ? .init(title: "Download Version…", identifier: provider.lowercased() + "-download-version", admits: canDownloadRow) { choice, _ in
                .init(id: choice.id, action: .download)
            } : nil
        let makeCurrent: Button? = hasText && versions.contains(where: { canMakeCurrent?($0.id) == true })
            ? .init(title: "Make Earlier Version Current…", identifier: "s3-make-earlier-version-current",
                admits: { canOpenRow($0) && canMakeCurrent?($0.id) == true }) { choice, _ in
                .init(id: choice.id, makesEarlierVersionCurrent: true)
            } : nil
        let sheet = NativeChoiceSheet(title: "\(provider) Version History", heading: file, rows: rows,
            primary: hasText ? open : download ?? open, alternate: compare, additional: hasText ? download : nil,
            option: offersDraft ? .init(title: "Open as an editable local draft",
                help: "Applies to Open Version. Saves the earlier text as a new local file.", initial: false) : nil,
            note: isIncomplete ? "Some versions could not be shown." : nil, selectionAction: makeCurrent,
            size: .init(width: hasText && download != nil ? 660 : 560, height: makeCurrent == nil ? 320 : 356))
        #if DEBUG
        if let verification {
            guard let root = sheet.contentForVerification, let chosen = verification(root),
                  rows.contains(where: { $0.value.id == chosen.id && $0.isEnabled }),
                  !chosen.opensEditableDraft || offersDraft && chosen.action == .open else { return nil }
            if chosen.makesEarlierVersionCurrent {
                guard chosen.action == .open, !chosen.opensEditableDraft, let makeCurrent, makeCurrent.canChoose(chosen) else { return nil }
                return makeCurrent.resolve(chosen, false)
            }
            switch chosen.action {
            case .open: return open.canChoose(chosen) ? open.resolve(chosen, chosen.opensEditableDraft) : nil
            case .compare: return compare?.canChoose(chosen) == true ? chosen : nil
            case .download: return download?.canChoose(chosen) == true ? chosen : nil
            }
        }
        #endif
        let choice = await sheet.choose(in: window)
        if choice != nil, current(), sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        return choice
    }

    static func suggestedDownloadName(for name: String) -> String {
        let file = name as NSString
        let suffix = file.pathExtension.isEmpty ? "" : "." + file.pathExtension
        let proposed = file.deletingPathExtension + " (earlier version)" + suffix
        if CloudDownloadPresentation.validPaneFilename(proposed) { return proposed }
        let fallback = "Earlier Version" + suffix
        return CloudDownloadPresentation.validPaneFilename(fallback) ? fallback : "Earlier Version"
    }

    static func downloadStatus(for result: RecoverableOperationResult) -> String {
        CloudDownloadPresentation.status(for: result, completed: "Downloaded the earlier version.")
    }

    func showComparison(_ pair: TextComparisonDocuments, provider: String, file: String, savedAt: Date,
                        in window: NSWindow, from browser: BrowserViewController) -> Bool {
        let date = savedAt.formatted(date: .abbreviated, time: .shortened)
        let labels = EditorComparisonWindow.Labels(title: "\(provider) Version Comparison", source: file,
            left: "Saved Version · " + date, right: "Current on \(provider)",
            detail: "Read-only snapshots. Open Version History again to check for changes.", refresh: nil)
        return showComparison(pair, file: file, labels: labels, in: window, from: browser)
    }

    func showComparison(_ pair: TextComparisonDocuments, file: String, labels: EditorComparisonWindow.Labels,
                        in window: NSWindow, from browser: BrowserViewController) -> Bool {
        let settings = browser.settings
        let language = settings.editorPreferences.language(forFilename: file)
        let capture = EditorComparisonCapture(documents: pair, leftLanguage: language, rightLanguage: language)
        let view = comparison ?? EditorComparisonWindow(relativeTo: window, settings: settings,
            pointSize: CGFloat(settings.editorPreferences.basePointSize) * settings.interfaceSize.scale, labels: labels) {
                throw EditorComparisonLoadFailure.unavailable(labels.detail)
            }
        comparison = view
        view.didClose = { [weak self, weak view] in
            if self?.comparison === view { self?.comparison = nil }
        }
        return view.present(capture, labels: labels, visible: !browser.isControlledVerification)
    }

    func takeComparison() -> EditorComparisonWindow? {
        let window = comparison
        comparison = nil
        return window
    }

    #if DEBUG
    var verifiedComparison: EditorComparisonPlan? { comparison?.planForVerification }
    #endif
}
