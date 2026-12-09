import AppKit
import Combine
import Darwin
import ExplorerCore
import LocalStorage
import StorageAnalysis

@MainActor
final class BrowserFolderSummaryController {
    private weak var browser: BrowserViewController?
    private let owner = UUID()
    private var target: FileEntry?
    private var dwell: Task<Void, Never>?
    private var fileMetadataTask: Task<Void, Never>?
    private var fade: Task<Void, Never>?
    private var card: FolderSummaryCard?
    private var fadingCard: FolderSummaryCard?
    private var subscriptions: Set<AnyCancellable> = []
    private var observations: [BrowserNotificationObservation] = []
    private var revision = UUID()
    private var lastDiagnosticTarget: FileEntry?
    var isVisible: Bool { card?.superview != nil }
    #if DEBUG
    var summaryTextsForVerification: (size: String, counts: String)? { card?.valueTextsForVerification }
    var summaryStateForVerification: String { card?.stateForVerification ?? "no card" }
    var summaryPresentationForVerification: (fontSizes: [CGFloat], labelsFit: Bool)? {
        card?.presentationForVerification
    }
    private(set) var checkpointForVerification: DiagnosticContext?
    #endif

    init(browser: BrowserViewController) {
        self.browser = browser
        browser.table.onSummaryPointer = { [weak self, weak browser] point in
            guard let self, let browser, !browser.usesFileIcons, !browser.usesMillerColumns else { return }
            let entry = Self.visibleTableEntry(at: point, in: browser)
            self.pointer(entry: entry, point: point, source: browser.table)
        }
        browser.iconBrowser.collectionView.onSummaryPointer = { [weak self, weak browser] point in
            guard let self, let browser, browser.usesFileIcons, !browser.usesMillerColumns else { return }
            let entry = Self.visibleIconEntry(at: point, in: browser)
            self.pointer(entry: entry, point: point, source: browser.iconBrowser.collectionView)
        }
        browser.settings.$folderSummariesEnabled.combineLatest(browser.settings.$folderSummaryDelay)
            .dropFirst().sink { [weak self, weak browser] enabled, _ in
                self?.cancel()
                browser?.iconBrowser.showsFolderSummaries = enabled
                if !enabled { ApplicationStorageAnalysis.shared.clearCachedSummaries() }
            }.store(in: &subscriptions)
        browser.iconBrowser.showsFolderSummaries = browser.settings.folderSummariesEnabled
        browser.settings.$interfaceSize.removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.cancel()
        }.store(in: &subscriptions)
        for scroll in [browser.folderScroll, browser.iconBrowser.scrollView] {
            observations.append(BrowserNotificationObservation(name: NSView.boundsDidChangeNotification,
                object: scroll.contentView) { [weak self] _ in MainActor.assumeIsolated { self?.cancel(reason: .scrolled) } })
        }
        observations.append(BrowserNotificationObservation(name: NSApplication.didResignActiveNotification) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel(reason: .windowDeactivated) }
        })
        for name in [NSWindow.didResignKeyNotification, NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
            observations.append(BrowserNotificationObservation(name: name) { [weak self] note in
                let senderID = note.object.map { ObjectIdentifier($0 as AnyObject) }
                MainActor.assumeIsolated {
                    guard let self, let window = self.browser?.view.window,
                          senderID == ObjectIdentifier(window) else { return }
                    self.cancel(reason: .windowDeactivated)
                }
            })
        }
    }

    private static func visibleTableEntry(at point: NSPoint?, in browser: BrowserViewController) -> FileEntry? {
        guard let point else { return nil }
        let visibleBody = browser.table.unobstructedVisibleContentRect()
        guard visibleBody.contains(point) else { return nil }
        let row = browser.table.row(at: point)
        guard row >= 0, browser.displayedEntries.indices.contains(row) else { return nil }
        let rowRect = browser.table.rect(ofRow: row)
        guard rowRect.intersection(visibleBody).height >= 4 else { return nil }
        return browser.displayedEntries[row]
    }

    private static func visibleIconEntry(at point: NSPoint?, in browser: BrowserViewController) -> FileEntry? {
        guard let point else { return nil }
        let visibleBody = browser.iconBrowser.collectionView.unobstructedVisibleContentRect()
        guard visibleBody.contains(point) else { return nil }
        return browser.iconBrowser.summaryEntry(at: point)
    }

    private func isStillVisible(entry: FileEntry, at point: NSPoint, source: NSView, browser: BrowserViewController) -> Bool {
        if source === browser.table {
            return Self.visibleTableEntry(at: point, in: browser) == entry
        }
        if source === browser.iconBrowser.collectionView {
            return Self.visibleIconEntry(at: point, in: browser) == entry
        }
        return false
    }

    private func pointer(entry: FileEntry?, point: NSPoint?, source: NSView) {
        if entry == nil { lastDiagnosticTarget = nil }
        if let browser, let entry, entry.kind == .directory, entry != lastDiagnosticTarget {
            lastDiagnosticTarget = entry
            let flags = conditions(browser: browser, source: source)
            record(.hoverAdmission, phase: flags.isEmpty ? .requested : .blocked, flags: flags)
        }
        guard let browser, browser.settings.folderSummariesEnabled, !browser.isBrowserSuspended,
              !browser.isArchiveLocation, !browser.isRemoteLocation,
              !browser.isLoading, !browser.metadataSearch.isShowingResults, !browser.showsComputerVolumes,
              source.window?.isKeyWindow == true, NSEvent.pressedMouseButtons == 0,
              let entry, let point else { cancel(); return }
        guard target != entry else { return }
        cancel()
        target = entry
        let token = revision, visit = browser.sessionID, presentation = browser.filePresentationID
        if entry.kind == .directory {
            record(.hoverDwell, phase: .waiting)
        }
        let rawDelay = browser.settings.folderSummaryDelay
        let delay = rawDelay.isFinite ? min(5, max(0.3, rawDelay)) : 1
        dwell = Task { @MainActor [weak self, weak browser, weak source] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, let browser, let source, self.revision == token,
                  browser.sessionID == visit, browser.filePresentationID == presentation,
                  browser.settings.folderSummariesEnabled, !browser.isBrowserSuspended,
                  source.window?.isKeyWindow == true, NSEvent.pressedMouseButtons == 0,
                  self.isStillVisible(entry: entry, at: point, source: source, browser: browser) else {
                if let self, let browser, let source, entry.kind == .directory {
                    var flags = self.conditions(browser: browser, source: source)
                    if browser.sessionID != visit { flags.append(.visitChanged) }
                    if browser.filePresentationID != presentation { flags.append(.presentationChanged) }
                    self.record(.hoverDwell, phase: .blocked, flags: flags)
                }
                return
            }
            if entry.kind == .directory {
                self.record(.hoverScan, phase: .presenting)
                self.show(entry: entry, at: point, source: source, browser: browser)
                ApplicationStorageAnalysis.shared.beginHover(owner: self.owner, entry: entry, browser: browser) { [weak self] value in
                    guard let self, self.revision == token else { return }
                    self.card?.render(value)
                    if let browser = self.browser, let card = self.card {
                        self.layoutCard(card, near: point, source: source, in: browser.view)
                    }
                }
            } else {
                self.show(entry: entry, at: point, source: source, browser: browser)
                self.loadInstantFileMetadata(for: entry, token: token, point: point, source: source)
            }
        }
    }

    private func loadInstantFileMetadata(for entry: FileEntry, token: UUID, point: NSPoint, source: NSView) {
        let initial = FileMiniProperties.immediate(from: entry)
        card?.renderFile(initial)
        if let browser, let card {
            layoutCard(card, near: point, source: source, in: browser.view)
        }
        let url = entry.url
        let fallbackSize = entry.byteCount
        let fallbackModified = entry.modifiedAt
        let tags = entry.finderTags
        let isSymlink = entry.kind == .symbolicLink
        fileMetadataTask = Task.detached(priority: .utility) {
            let previousPolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
            setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            defer {
                if previousPolicy >= 0 {
                    setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previousPolicy)
                }
            }
            let keys: Set<URLResourceKey> = [
                .localizedTypeDescriptionKey,
                .fileSizeKey,
                .totalFileAllocatedSizeKey,
                .contentModificationDateKey,
                .isWritableKey,
                .isSymbolicLinkKey
            ]
            let values = try? url.resourceValues(forKeys: keys)
            let logical = values?.fileSize.map(Int64.init) ?? fallbackSize
            let allocated = values?.totalFileAllocatedSize.map(Int64.init)
            let kindDesc = values?.localizedTypeDescription ?? (isSymlink ? "Alias / Symlink" : "File")
            let modified = values?.contentModificationDate ?? fallbackModified
            let readOnly = values?.isWritable == false
            let linkTarget: String? = (isSymlink || values?.isSymbolicLink == true)
                ? (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path))
                : nil
            let enriched = FileMiniProperties(
                logicalSize: logical,
                allocatedSize: allocated,
                kindDescription: kindDesc,
                modified: modified,
                finderTags: tags,
                isReadOnly: readOnly,
                symlinkTarget: linkTarget
            )
            await MainActor.run { [weak self, weak source] in
                guard let self, self.revision == token else { return }
                self.card?.renderFile(enriched)
                if let browser = self.browser, let card = self.card, let source {
                    self.layoutCard(card, near: point, source: source, in: browser.view)
                }
            }
        }
    }

    private func conditions(browser: BrowserViewController, source: NSView) -> [DiagnosticStateFlag] {
        var flags: [DiagnosticStateFlag] = []
        if !browser.settings.folderSummariesEnabled { flags.append(.summariesDisabled) }
        if browser.isBrowserSuspended { flags.append(.browserSuspended) }
        if browser.isLoading { flags.append(.browserLoading) }
        if browser.metadataSearch.isShowingResults { flags.append(.searchResults) }
        if browser.showsComputerVolumes { flags.append(.computerView) }
        if source.window?.isKeyWindow != true { flags.append(.windowNotKey) }
        if NSEvent.pressedMouseButtons != 0 { flags.append(.mouseButtonDown) }
        return flags
    }
    private func record(_ checkpoint: DiagnosticCheckpoint, phase: DiagnosticPhase, flags: [DiagnosticStateFlag] = []) {
        let context = DiagnosticContext(checkpoint, flags: flags)
        #if DEBUG
        checkpointForVerification = context
        #endif
        ApplicationDiagnostics.shared.event(.analysis, phase, trace: revision, context: context)
    }

    private func show(entry: FileEntry, at point: NSPoint, source: NSView, browser: BrowserViewController) {
        fade?.cancel(); fadingCard?.removeFromSuperview(); fadingCard = nil
        let host = browser.view
        let icon = NSWorkspace.shared.icon(forFile: entry.url.path)
        let popoverStyle = BrowserThemeResolver.resolve(section: .popoversAndCards, configuration: browser.settings.theme, appAppearance: browser.settings.appearance)
        let card = FolderSummaryCard(name: entry.name, icon: icon, isDirectory: entry.kind == .directory, style: popoverStyle)
        InterfacePresentation.shared.register(card)
        host.addSubview(card, positioned: .above, relativeTo: nil)
        self.card = card
        layoutCard(card, near: point, source: source, in: host)
        ToolContentMotion.reveal(card, movesContent: false, motion: browser.settings.motion)
    }

    private func layoutCard(_ card: FolderSummaryCard, near point: NSPoint, source: NSView, in host: NSView) {
        let scale = InterfaceMetrics.scale
        let width = min(344 * scale, max(0, host.bounds.width - 16))
        let fittedHeight = max(142 * scale, card.fittedHeight(forWidth: width))
        let height = min(fittedHeight, max(0, host.bounds.height - 16))
        let anchor = source.convert(point, to: host)

        // Prefer placing to the right of the cursor, flipping left near the trailing edge.
        let rightX = anchor.x + 18
        let leftX = anchor.x - width - 14
        let rawX = (rightX + width + 8 <= host.bounds.maxX) ? rightX : leftX
        let x = min(max(host.bounds.minX + 8, rawX), max(host.bounds.minX + 8, host.bounds.maxX - width - 8))

        // Prefer placing below the cursor, flipping above near the bottom edge so it never clips or covers the search bar.
        let rawY: CGFloat
        if host.isFlipped {
            let belowY = anchor.y + 18
            let aboveY = anchor.y - height - 14
            rawY = (belowY + height + 8 <= host.bounds.maxY) ? belowY : aboveY
        } else {
            let belowY = anchor.y - height - 18
            let aboveY = anchor.y + 14
            rawY = (belowY >= host.bounds.minY + 8) ? belowY : aboveY
        }
        let y = min(max(host.bounds.minY + 8, rawY), max(host.bounds.minY + 8, host.bounds.maxY - height - 8))
        card.frame = NSRect(x: x, y: y, width: width, height: height)
        card.layoutSubtreeIfNeeded()
    }

    func cancel(reason: DiagnosticStateFlag? = nil) {
        guard target != nil || dwell != nil || fileMetadataTask != nil || card != nil else { return }
        if target?.kind == .directory || reason != nil {
            record(.hoverCancel, phase: .cancelled, flags: reason.map { [$0] } ?? [])
        }
        revision = UUID(); target = nil
        dwell?.cancel(); dwell = nil
        fileMetadataTask?.cancel(); fileMetadataTask = nil
        ApplicationStorageAnalysis.shared.endHover(owner: owner)
        guard let old = card else { return }
        card = nil
        old.stopActivity()
        fade?.cancel(); fadingCard?.removeFromSuperview(); fadingCard = old
        let opacity = old.layer?.presentation()?.opacity
        ToolContentMotion.finishEntrance(in: old)
        let motion = browser?.settings.motion ?? .init()
        if !motion.allows(.pages) || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            old.removeFromSuperview(); fadingCard = nil
        } else {
            if let opacity { old.alphaValue = CGFloat(opacity) }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12 * motion.mode.durationScale; old.animator().alphaValue = 0
            }
            fade = Task { @MainActor [weak self, weak old] in
                do { try await Task.sleep(for: .seconds(0.12 * motion.mode.durationScale + 0.01)) } catch { return }
                old?.removeFromSuperview()
                if self?.fadingCard === old { self?.fadingCard = nil }
            }
        }
    }
}

private struct FileMiniProperties: Sendable {
    let logicalSize: Int64?
    let allocatedSize: Int64?
    let kindDescription: String
    let modified: Date?
    let finderTags: [String]
    let isReadOnly: Bool
    let symlinkTarget: String?

    static func immediate(from entry: FileEntry) -> FileMiniProperties {
        let kind: String
        if entry.kind == .symbolicLink {
            kind = "Alias / Symlink"
        } else if let ext = entry.filenameExtension, !ext.isEmpty {
            kind = ext.uppercased() + " File"
        } else {
            kind = "File"
        }
        return FileMiniProperties(
            logicalSize: entry.byteCount,
            allocatedSize: nil,
            kindDescription: kind,
            modified: entry.modifiedAt,
            finderTags: entry.finderTags,
            isReadOnly: false,
            symlinkTarget: nil
        )
    }
}

/// Informational overlay; pointer/selection stay with the native file view.
@MainActor
final class FolderSummaryCard: NSVisualEffectView {
    private let iconView = NSImageView()
    private let title = label("", size: 13, weight: .semibold)
    private let divider = NSView()
    private let sizeLabel = label("Calculating…", size: 12)
    private let countsLabel = label("Reading folder metadata", size: 11, color: .secondaryLabelColor)
    private let stateLabel = NSTextField(wrappingLabelWithString: "Values update while you hover")
    private let spinner = NativeActivityIndicator()
    private let activity = UUID()
    private static let modifiedFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()
    #if DEBUG
    var showsActivityForVerification: Bool { spinner.showsActivityForVerification }
    var valueTextsForVerification: (size: String, counts: String) {
        (sizeLabel.stringValue, countsLabel.stringValue)
    }
    var stateForVerification: String { stateLabel.stringValue }
    var presentationForVerification: (fontSizes: [CGFloat], labelsFit: Bool) {
        layoutSubtreeIfNeeded()
        let fit = [title, sizeLabel, countsLabel, stateLabel].allSatisfy {
            bounds.insetBy(dx: -0.5, dy: -0.5).contains($0.convert($0.bounds, to: self))
                && $0.bounds.height + 0.5 >= $0.intrinsicContentSize.height
        }
        return ([title, sizeLabel, countsLabel, stateLabel].map { $0.font?.pointSize ?? 0 }, fit)
    }
    #endif

    init(name: String, icon: NSImage? = nil, isDirectory: Bool = true, style: TraverseResolvedSurfaceStyle? = nil) {
        super.init(frame: .zero)
        material = .popover; blendingMode = .withinWindow; state = .active
        wantsLayer = true; layer?.cornerRadius = 12
        layer?.borderWidth = 1
        if let style {
            appearance = style.appearanceOverride
            if style.isGlass {
                if let tint = style.tintColor {
                    layer?.backgroundColor = tint.withAlphaComponent(0.16).cgColor
                }
            } else {
                state = .inactive
                layer?.backgroundColor = style.opaqueColor.cgColor
            }
        }
        shadow = {
            let s = NSShadow()
            s.shadowColor = NSColor.black.withAlphaComponent(0.28)
            s.shadowBlurRadius = 12
            s.shadowOffset = NSSize(width: 0, height: -4)
            return s
        }()
        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        updateBorder()

        iconView.image = icon ?? NSImage(systemSymbolName: isDirectory ? "folder.fill" : "doc.fill", accessibilityDescription: nil)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 24).interfaceScaled.isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 24).interfaceScaled.isActive = true

        title.usesSingleLineMode = true
        title.maximumNumberOfLines = 1
        title.stringValue = name.singleLineDisplayName; title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        InterfaceMetrics.setFont(sizeLabel, base: .monospacedDigitSystemFont(ofSize: 12, weight: .medium))
        sizeLabel.lineBreakMode = .byTruncatingTail
        countsLabel.lineBreakMode = .byTruncatingTail
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        spinner.widthAnchor.constraint(equalToConstant: 14).interfaceScaled.isActive = true
        spinner.heightAnchor.constraint(equalToConstant: 14).interfaceScaled.isActive = true
        InterfaceMetrics.setFont(stateLabel, base: .systemFont(ofSize: 11)); stateLabel.textColor = .secondaryLabelColor
        stateLabel.maximumNumberOfLines = 2
        if !isDirectory {
            sizeLabel.stringValue = "Reading file details…"
            countsLabel.stringValue = ""
            stateLabel.stringValue = "Press Space for Quick Look · ⌘I for Properties"
        }

        let header = stack([iconView, title, spinner], orientation: .horizontal, spacing: 8)
        header.alignment = .centerY
        let content = stack([header, divider, sizeLabel, countsLabel, stateLabel], orientation: .vertical, spacing: 6)
        pin(content, inside: self, inset: 12)
        for row in [header, divider, sizeLabel, countsLabel, stateLabel] {
            row.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        setAccessibilityLabel((isDirectory ? "Folder summary for " : "File summary for ") + name)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorder()
    }

    func fittedHeight(forWidth width: CGFloat) -> CGFloat {
        stateLabel.preferredMaxLayoutWidth = max(180, width - 24)
        stateLabel.invalidateIntrinsicContentSize()
        layoutSubtreeIfNeeded()
        let contentHeight = (subviews.first?.fittingSize.height ?? 118) + 24
        return ceil(contentHeight)
    }

    private func updateBorder() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer?.borderColor = (isDark ? NSColor(white: 1.0, alpha: 0.12) : NSColor(white: 0.0, alpha: 0.10)).cgColor
            divider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(isDark ? 0.35 : 0.28).cgColor
            CATransaction.commit()
        }
    }

    func stopActivity() { spinner.show(false) }

    fileprivate func renderFile(_ info: FileMiniProperties) {
        spinner.show(false)
        if let logical = info.logicalSize {
            if let allocated = info.allocatedSize, allocated != logical {
                sizeLabel.stringValue = "\(FileSizeText.string(logical)) · \(FileSizeText.string(allocated)) on disk"
            } else {
                sizeLabel.stringValue = FileSizeText.string(logical)
            }
        } else {
            sizeLabel.stringValue = "Size unavailable"
        }
        var metaParts: [String] = [info.kindDescription]
        if let modified = info.modified {
            metaParts.append(Self.modifiedFormatter.string(from: modified))
        }
        if !info.finderTags.isEmpty {
            metaParts.append("Tags: " + info.finderTags.prefix(3).joined(separator: ", "))
        }
        countsLabel.stringValue = metaParts.joined(separator: " · ")

        if let target = info.symlinkTarget, !target.isEmpty {
            stateLabel.stringValue = "Symlink → \(target)"
        } else if info.isReadOnly {
            stateLabel.stringValue = "Read-only · Space for Quick Look · ⌘I for Properties"
        } else {
            stateLabel.stringValue = "Space for Quick Look · ⌘I for Properties"
        }
        stateLabel.preferredMaxLayoutWidth = max(220, bounds.width - 24)
        stateLabel.invalidateIntrinsicContentSize()
    }

    func render(_ value: FolderSummaryValue) {
        if let counts = value.counts {
            countsLabel.stringValue = "\(plural(counts.regularFiles, "file")) · \(plural(counts.directories, "folder")) · \(plural(counts.symbolicLinks, "link"))"
        } else {
            countsLabel.stringValue = value.isRunning ? "Reading folder metadata" : "No counts available"
        }
        if let bytes = value.bytes {
            let fileCount = value.counts?.regularFiles ?? 0
            let dirCount = value.counts?.directories ?? 0
            let accessDenied = value.coverage[.accessDenied] > 0
            if !value.isComplete && fileCount == 0 && dirCount > 0 && accessDenied {
                sizeLabel.stringValue = "Size unavailable · protected subfolders"
            } else {
                sizeLabel.stringValue = metric(bytes.allForkLogical, files: fileCount) + " · " + metric(bytes.allForkAllocated, files: fileCount) + " allocated"
            }
        } else {
            sizeLabel.stringValue = value.isRunning ? "Calculating…" : "Size not calculated"
        }
        stateLabel.stringValue = value.message
        spinner.show(value.isRunning, delayingFor: activity)
        stateLabel.preferredMaxLayoutWidth = max(220, bounds.width - 24)
        stateLabel.invalidateIntrinsicContentSize()
    }

    private func plural(_ count: UInt64, _ noun: String) -> String {
        count == 1 ? "1 \(noun)" : "\(count) \(noun)s"
    }

    private func metric(_ value: AnalysisMetricSubtotal, files: UInt64) -> String {
        guard !value.overflowed, let bytes = value.knownBytes, let signed = Int64(exactly: bytes) else { return "Unavailable" }
        let missing = value.notReturnedCount + value.failedCount
        if files > 0, missing >= files { return "Unknown" }
        return (missing > 0 ? "Known " : "") + FileSizeText.string(signed)
    }
}
