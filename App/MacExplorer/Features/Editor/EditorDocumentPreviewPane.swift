import AppKit

@MainActor final class EditorDocumentPreviewPane: NSStackView {
    struct SourcePosition {
        let line: Int
        let offset: Int?
    }

    let format: EditorDocumentPreview.Format
    let reading: TextPreviewView
    let structure: EditorStructureOutline?
    private let structureScroll: NSScrollView?
    let sourceButton = NSButton(title: "Go to Source", target: nil, action: nil)
    let revealButton = NSButton(title: "Show in Preview", target: nil, action: nil)
    let followButton = NSButton(frame: .zero)
    private let heading = NSTextField(labelWithString: "")
    private let header = NSStackView()
    private let headerActions = NSStackView()
    private let headerSpacer = NSView()
    private let filterButton = NSButton(frame: .zero)
    let filterField = NSSearchField()
    private let filterInput = NativeQueryInput()
    private let changedLines = NSButton(checkboxWithTitle: "Changed lines", target: nil, action: nil)
    private let filterCount = NSTextField(labelWithString: "")
    private let filterBar = NSStackView()
    private var showsFilter = false
    var onSource: ((SourcePosition, UUID) -> Void)?
    private var displayed: (EditorDocumentPreview, UUID)?
    private var currentGeneration: UUID?
    private var sourcePositions: [(displayOffset: Int, source: SourcePosition, range: Range<Int>?)] = []
    private var followedOffset: Int?
    private var scale: CGFloat = 0
    private var palette: EditorSyntaxPalette
    private var fontFamily: EditorFontFamily

    init(format: EditorDocumentPreview.Format, palette: EditorSyntaxPalette, findColor: NSColor = .systemBlue,
         fontFamily: EditorFontFamily = .system) {
        self.format = format
        self.palette = palette
        self.fontFamily = fontFamily
        reading = TextPreviewView(accessibilityLabel: "Rendered \(format.name)")
        structure = format.usesStructure ? EditorStructureOutline(title: format.title, findColor: findColor) : nil
        structureScroll = structure == nil ? nil : NSScrollView()
        super.init(frame: .zero)
        orientation = .vertical; alignment = .leading; spacing = 4
        heading.stringValue = format.title
        heading.lineBreakMode = .byTruncatingTail
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        InterfaceMetrics.setFont(heading, base: .systemFont(ofSize: 12, weight: .semibold))
        sourceButton.target = self; sourceButton.action = #selector(goToSelectedSource)
        sourceButton.toolTip = "Go to the source line of the selected block."
        sourceButton.setAccessibilityIdentifier("editor-preview-source")
        revealButton.toolTip = "Show the source editor’s current block in Preview."
        revealButton.setAccessibilityIdentifier("editor-preview-reveal")
        followButton.image = NSImage(systemSymbolName: "link", accessibilityDescription: nil)
        followButton.imagePosition = .imageOnly
        followButton.setButtonType(.pushOnPushOff)
        followButton.bezelStyle = .recessed
        followButton.controlSize = .small
        followButton.toolTip = "Follow Source Scroll"
        followButton.setAccessibilityLabel("Follow Source Scroll")
        followButton.setAccessibilityIdentifier("editor-preview-follow")
        for button in [sourceButton, revealButton] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.isEnabled = false
        }
        setAccessibilityLabel(format.title)
        headerActions.orientation = .horizontal; headerActions.alignment = .centerY
        for button in [followButton, revealButton, sourceButton] { headerActions.addArrangedSubview(button) }
        for child in [heading, headerSpacer, headerActions] { header.addArrangedSubview(child) }
        header.orientation = .horizontal; header.alignment = .centerY
        header.edgeInsets = .init(top: 0, left: 8, bottom: 0, right: 8)
        header.setContentHuggingPriority(.required, for: .vertical)
        if let structure, let structureScroll {
            filterButton.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
            filterButton.imagePosition = .imageOnly
            filterButton.setButtonType(.pushOnPushOff)
            filterButton.bezelStyle = .recessed
            filterButton.controlSize = .small
            filterButton.target = self; filterButton.action = #selector(toggleFilter)
            filterButton.toolTip = "Filter Keys and Values"
            filterButton.setAccessibilityLabel("Filter Keys and Values")
            filterButton.setAccessibilityIdentifier("editor-preview-filter-toggle")
            headerActions.insertArrangedSubview(filterButton, at: 0)
            filterField.placeholderString = "Filter keys and values"
            filterField.setAccessibilityLabel("Filter keys and values")
            filterField.setAccessibilityIdentifier("editor-preview-filter")
            filterField.sendsSearchStringImmediately = true
            filterField.delegate = filterInput
            filterField.target = self; filterField.action = #selector(commitFilter)
            changedLines.target = self; changedLines.action = #selector(toggleChangedLines)
            changedLines.controlSize = .small
            changedLines.toolTip = "Show rows on lines added or edited since the last save."
            changedLines.setAccessibilityLabel("Show only rows on changed lines")
            changedLines.setAccessibilityIdentifier("editor-preview-changed-lines")
            InterfaceMetrics.setFont(filterField, base: .systemFont(ofSize: 12))
            InterfaceMetrics.setFont(changedLines, base: .systemFont(ofSize: 11))
            InterfaceMetrics.setFont(filterCount, base: .systemFont(ofSize: 11))
            filterCount.textColor = .secondaryLabelColor
            filterCount.setContentHuggingPriority(.required, for: .horizontal)
            filterBar.orientation = .horizontal; filterBar.alignment = .centerY
            filterBar.edgeInsets = header.edgeInsets
            filterBar.setContentHuggingPriority(.required, for: .vertical)
            for control in [filterField, changedLines, filterCount] { filterBar.addArrangedSubview(control) }
            filterInput.onChange = { [weak self] text in self?.structure?.setFilter(text) }
            filterInput.onCommand = { [weak self] command in self?.filterCommand(command) == true }
            structureScroll.documentView = structure
            structureScroll.hasVerticalScroller = true
            structureScroll.hasHorizontalScroller = true
            structureScroll.autohidesScrollers = true
            structureScroll.drawsBackground = false
            structure.onSelectionChange = { [weak self] in self?.updateNavigationButtons() }
            structure.onOpen = { [weak self] in self?.goToSelectedSource() }
            structure.canUseSelectedValue = { [weak self] in self?.canNavigate == true }
        }
        for child in [header] + (structure == nil ? [] : [filterBar]) + [reading] + (structureScroll.map { [$0] } ?? []) {
            if child !== header && child !== filterBar { child.setContentHuggingPriority(.defaultLow, for: .vertical) }
            addArrangedSubview(child)
            child.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        reading.textView.textContainerInset = .init(width: 10, height: 8)
        render(nil)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        updateHeaderLayout()
        super.layout()
        if scale != InterfaceMetrics.scale { render(displayed?.0, preservesSelection: true) }
    }

    private func updateHeaderLayout() {
        let available = bounds.width - header.edgeInsets.left - header.edgeInsets.right
        let required = heading.intrinsicContentSize.width + headerActions.fittingSize.width + 2 * header.spacing
        let stacked = available < required
        let orientation: NSUserInterfaceLayoutOrientation = stacked ? .vertical : .horizontal
        guard header.orientation != orientation else { return }
        header.orientation = orientation
        header.alignment = stacked ? .leading : .centerY
        headerSpacer.isHidden = stacked
    }

    func applySourceStyle(palette: EditorSyntaxPalette, fontFamily: EditorFontFamily) {
        let needsRerender = self.fontFamily != fontFamily || (self.palette != palette && (format == .markdown || format == .notebook))
        self.palette = palette
        self.fontFamily = fontFamily
        if needsRerender, !format.usesStructure, let displayed { render(displayed.0, preservesSelection: true) }
    }

    func present(_ value: EditorDocumentPreview?, for generation: UUID, lineChanges: EditorUnsavedLineChanges? = nil) {
        guard let value else {
            currentGeneration = nil
            // Keep a filtered outline steady while its new generation prepares.
            if structure?.filtersChangedLines != true { structure?.updateLineChanges(nil) }
            updateNavigationButtons()
            return
        }
        currentGeneration = generation
        if displayed?.1 == generation, scale == InterfaceMetrics.scale {
            structure?.updateLineChanges(lineChanges)
            updateNavigationButtons()
            return
        }
        structure?.updateLineChanges(lineChanges, refreshingRows: false)
        displayed = (value, generation)
        render(value)
    }

    private func render(_ value: EditorDocumentPreview?, preservesSelection: Bool = false) {
        scale = InterfaceMetrics.scale
        if let structure, let structureScroll, case .document(let blocks) = value, !blocks.isEmpty {
            let restoreFocus = window?.firstResponder === reading.textView
            sourcePositions.removeAll(keepingCapacity: true)
            structureScroll.isHidden = false
            reading.isHidden = true
            updateFilterVisibility()
            structure.present(blocks)
            if restoreFocus { window?.makeFirstResponder(structure) }
            return
        }
        let restoreFocus = structure.map { window?.firstResponder === $0 || filterOwnsFocus(window?.firstResponder) } ?? false
        structureScroll?.isHidden = true
        updateFilterVisibility()
        reading.isHidden = false
        if restoreFocus { window?.makeFirstResponder(reading.textView) }
        let result = NSMutableAttributedString()
        let oldViewport = reading.contentView.bounds.origin
        let previousSelections = reading.textView.selectedRanges
        sourcePositions.removeAll(keepingCapacity: true)
        followedOffset = nil
        let wraps: Bool
        switch value {
        case .document(let blocks) where !blocks.isEmpty:
            wraps = format.delimiter == nil
            appendDocument(blocks, to: result)
        default:
            wraps = true
            let message: String = switch value {
            case .none: "Preparing preview…"
            case .document: "Add \(format.name) content to see it here."
            case .unavailable(let message): message
            }
            result.append(NSAttributedString(string: message, attributes: [
                .font: InterfaceMetrics.font(12), .foregroundColor: NSColor.secondaryLabelColor
            ]))
        }
        if reading.hasHorizontalScroller == wraps { reading.setWrapping(wraps) }
        reading.textView.textStorage?.setAttributedString(result)
        if preservesSelection {
            reading.textView.setSelectedRanges(previousSelections, affinity: reading.textView.selectionAffinity, stillSelecting: false)
        }
        EditorTextViewport.scroll(reading, to: oldViewport)
        updateNavigationButtons()
    }

    private var visibleStructure: EditorStructureOutline? { structureScroll?.isHidden == false ? structure : nil }
    var focusTarget: NSView { if let visibleStructure { visibleStructure } else { reading.textView } }
    var canNavigate: Bool { displayed?.1 == currentGeneration && (visibleStructure?.hasSource ?? !sourcePositions.isEmpty) }
    var canGoToSource: Bool { canNavigate && (visibleStructure == nil || visibleStructure?.selectedSource != nil) }

    var supportsStyledCopy: Bool { format == .markdown || format == .html }
    var canCopyStyledText: Bool { styledCopySelection != nil }

    private var styledCopySelection: NSRange? {
        let text = reading.textView
        let range = text.selectedRange()
        guard supportsStyledCopy, canNavigate, text.selectedRanges.count == 1, range.length > 0,
              Range(range, in: text.string) != nil else { return nil }
        return range
    }

    func copyStyledText(to pasteboard: NSPasteboard) -> Bool {
        let text = reading.textView
        guard let selection = styledCopySelection, let rich = text.rtf(from: selection),
              !rich.isEmpty, rich.count <= 2 << 20 else { return false }
        let item = NSPasteboardItem()
        let plain = (text.string as NSString).substring(with: selection)
        guard item.setString(plain, forType: .string), item.setData(rich, forType: .rtf) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    private func updateNavigationButtons() {
        sourceButton.isEnabled = canGoToSource
        revealButton.isEnabled = canNavigate
        if let structure, structure.hasActiveFilter {
            if structure.filtersChangedLines && !structure.canFilterChangedLines {
                filterCount.stringValue = "Changes unavailable"
            } else if structure.filter.isEmpty {
                filterCount.stringValue = "\(structure.matchCount.formatted()) shown"
            } else {
                filterCount.stringValue = "\(structure.matchCount.formatted()) \(structure.matchCount == 1 ? "match" : "matches")"
            }
            filterCount.isHidden = false
        } else { filterCount.isHidden = true }
        changedLines.state = structure?.filtersChangedLines == true ? .on : .off
        changedLines.isEnabled = changedLines.state == .on
            || (currentGeneration != nil && structure?.canFilterChangedLines == true)
    }

    func ownsFocus(_ responder: NSResponder?) -> Bool {
        filterOwnsFocus(responder) || (responder as? NSView)?.isDescendant(of: self) == true
    }

    private func filterOwnsFocus(_ responder: NSResponder?) -> Bool {
        responder === filterField || filterField.currentEditor().map { responder === $0 } == true
    }

    func canFind(_ action: NSTextFinder.Action) -> Bool {
        if let structure = visibleStructure {
            return switch action {
            case .showFindInterface: true
            case .hideFindInterface: showsFilter
            case .nextMatch, .previousMatch: structure.matchCount > 0
            default: false
            }
        }
        return switch action {
        case .showFindInterface, .hideFindInterface, .nextMatch, .previousMatch: true
        case .setSearchString: reading.textView.selectedRange().length > 0
        default: false
        }
    }

    func performFind(_ action: NSTextFinder.Action, sender: NSMenuItem) {
        guard canFind(action) else { return }
        guard let structure = visibleStructure else { reading.textView.performTextFinderAction(sender); return }
        switch action {
        case .showFindInterface: showFilter()
        case .hideFindInterface: hideFilter()
        case .nextMatch, .previousMatch: _ = structure.selectMatch(forward: action == .nextMatch)
        default: break
        }
    }

    @objc private func toggleFilter() { if showsFilter { hideFilter() } else { showFilter() } }
    @objc private func commitFilter() { structure?.setFilter(filterField.stringValue) }
    @objc private func toggleChangedLines() {
        if let structure = visibleStructure, showsFilter, window?.attachedSheet == nil,
           (window?.firstResponder as? NSTextView)?.hasMarkedText() != true,
           structure.filtersChangedLines || currentGeneration != nil && structure.canFilterChangedLines {
            structure.setFilter(structure.filter, changedLinesOnly: changedLines.state == .on)
        }
        updateNavigationButtons()
    }

    private func showFilter() {
        guard visibleStructure != nil else { return }
        showsFilter = true
        updateFilterVisibility()
        window?.recalculateKeyViewLoop()
        if window?.makeFirstResponder(filterField) == true { filterField.selectText(nil) }
    }

    private func clearFilter() {
        filterField.stringValue = ""
        (filterField.currentEditor() as? NSTextView)?.string = ""
        structure?.setFilter("", changedLinesOnly: false)
    }

    private func hideFilter() {
        if filterOwnsFocus(window?.firstResponder), let structure { window?.makeFirstResponder(structure) }
        clearFilter()
        showsFilter = false
        updateFilterVisibility()
        window?.recalculateKeyViewLoop()
    }

    private func updateFilterVisibility() {
        let available = visibleStructure != nil
        filterButton.isHidden = !available
        filterButton.state = showsFilter ? .on : .off
        filterBar.isHidden = !available || !showsFilter
    }

    private func filterCommand(_ command: NativeQueryInput.Command) -> Bool {
        guard let structure = visibleStructure, showsFilter else { return false }
        switch command {
        case .submit, .up, .down:
            if structure.selectMatch(forward: command != .up), command == .submit { window?.makeFirstResponder(structure) }
        case .cancel: hideFilter()
        }
        return true
    }

    private func renderedOffset(for sourceLine: Int, sourceOffset: Int?, generation: UUID) -> Int? {
        guard canNavigate, currentGeneration == generation else { return nil }
        if format == .notebook {
            guard let sourceOffset else { return nil }
            return sourcePositions.first(where: { $0.range?.contains(sourceOffset) == true })?.displayOffset
        }
        let match = sourcePositions.last { item in
            if let sourceOffset, let offset = item.source.offset { return offset <= sourceOffset }
            return item.source.line <= sourceLine
        }
        return (match ?? sourcePositions.first)?.displayOffset
    }

    func reveal(sourceLine: Int, sourceOffset: Int? = nil, generation: UUID) -> Bool {
        if let visibleStructure {
            guard canNavigate, currentGeneration == generation else { return false }
            if visibleStructure.reveal(line: sourceLine, offset: sourceOffset) { return true }
            guard visibleStructure.hasActiveFilter else { return false }
            clearFilter()
            return visibleStructure.reveal(line: sourceLine, offset: sourceOffset)
        }
        guard let offset = renderedOffset(for: sourceLine, sourceOffset: sourceOffset, generation: generation) else { return false }
        let selection = NSRange(location: offset, length: 0)
        reading.textView.setSelectedRange(selection)
        reading.textView.scrollRangeToVisible(selection)
        return true
    }

    func setFollowsSource(_ follows: Bool) {
        followButton.state = follows ? .on : .off
        followedOffset = nil
        structure?.resetFollow()
    }

    func follow(sourceLine: Int, sourceOffset: Int? = nil, generation: UUID) {
        if let visibleStructure {
            if canNavigate && currentGeneration == generation { visibleStructure.follow(line: sourceLine, offset: sourceOffset) }
            return
        }
        guard let offset = renderedOffset(for: sourceLine, sourceOffset: sourceOffset, generation: generation), offset != followedOffset,
              !reading.contentView.bounds.isEmpty,
              let origin = EditorTextViewport.origin(in: reading, for: reading.textView, character: offset) else { return }
        followedOffset = offset
        EditorTextViewport.scroll(reading, to: origin)
    }

    private func appendDocument(_ blocks: [EditorDocumentPreview.Block], to result: NSMutableAttributedString) {
        var tableEnd = 0
        var layout: TableLayout?
        for (index, block) in blocks.enumerated() {
            var startsTable = false
            if let identity = block.tableIdentity, index >= tableEnd {
                let table = blocks[index...].prefix { $0.tableIdentity == identity }
                tableEnd = index + table.count
                layout = tableLayout(for: table)
                startsTable = true
            }
            if let line = block.sourceLine {
                sourcePositions.append((result.length, .init(line: line, offset: block.sourceOffset), block.sourceRange))
            }
            append(block, to: result, table: index < tableEnd ? layout : nil, startsTable: startsTable)
        }
    }

    private struct TableLayout {
        let tabs: [NSTextTab]
        let leadsWithTab: Bool
    }

    private func tableFont(header: Bool) -> NSFont {
        if fontFamily == .system { return .monospacedSystemFont(ofSize: 12 * scale, weight: header ? .semibold : .regular) }
        let font = fontFamily.nativeFont(ofSize: 12 * scale)
        return header ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) : font
    }

    private func tableLayout(for rows: ArraySlice<EditorDocumentPreview.Block>) -> TableLayout {
        let measuredColumns = 12
        var widths: [CGFloat] = []
        for row in rows {
            guard case .tableRow(let header, _) = row.kind else { continue }
            let font = tableFont(header: header)
            var column = 0
            var width: CGFloat = 0
            for span in row.spans {
                guard column < measuredColumns else { break }
                if span.isTableSeparator {
                    if column == widths.count { widths.append(0) }
                    widths[column] = max(widths[column], width)
                    column += 1
                    width = 0
                } else {
                    width += (span.text as NSString).size(withAttributes: [.font: spanFont(span, base: font)]).width
                }
            }
            if column < measuredColumns {
                if column == widths.count { widths.append(0) }
                widths[column] = max(widths[column], width)
            }
        }
        let first = rows.first
        let alignments = first?.columnAlignments ?? []
        var offset = CGFloat((first?.listDepth ?? 0) + (first?.quoteDepth ?? 0)) * 12 * scale
        let separatorWidth = ("│" as NSString).size(withAttributes: [.font: tableFont(header: false)]).width
        var tabs: [NSTextTab] = []
        var leadsWithTab = false
        for (column, measured) in widths.enumerated() {
            let width = ceil(max(24 * scale, measured))
            let alignment: NSTextAlignment
            switch alignments.indices.contains(column) ? alignments[column] : .left {
            case .right: alignment = .right
            case .center: alignment = .center
            default: alignment = .left
            }
            if column == 0 { leadsWithTab = alignment != .left }
            if column > 0 || leadsWithTab {
                let anchor = alignment == .right ? offset + width : alignment == .center ? offset + width / 2 : offset
                tabs.append(NSTextTab(textAlignment: alignment, location: anchor))
            }
            if column + 1 < widths.count {
                let separator = offset + width + 8 * scale
                tabs.append(NSTextTab(textAlignment: .left, location: separator))
                offset = separator + ceil(separatorWidth) + 8 * scale
            }
        }
        return .init(tabs: tabs, leadsWithTab: leadsWithTab)
    }

    private func spanFont(_ span: EditorDocumentPreview.Span, base: NSFont) -> NSFont {
        var font = span.emphasis.contains(.code) ? fontFamily.nativeFont(ofSize: base.pointSize * 0.93) : base
        if span.emphasis.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        if span.emphasis.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        return font
    }

    private func append(_ block: EditorDocumentPreview.Block, to result: NSMutableAttributedString,
                        table: TableLayout?, startsTable: Bool) {
        let start = result.length
        let style = NSMutableParagraphStyle()
        let inset = CGFloat(block.listDepth + block.quoteDepth) * 12 * scale
        style.headIndent = inset + (block.listMarker == nil ? 0 : 15 * scale)
        style.firstLineHeadIndent = inset
        style.paragraphSpacing = 8 * scale
        if block.listDepth > 0 { style.paragraphSpacing = 3 * scale }
        let prefix = (block.quoteDepth > 0 && block.listDepth == 0 ? "│  " : "") + (block.listMarker.map { $0 + " " } ?? "")
        let base: NSFont
        switch block.kind {
        case .heading(let level):
            base = InterfaceMetrics.font(CGFloat(max(15, 25 - level * 2)), weight: .semibold)
            style.paragraphSpacingBefore = start == 0 ? 0 : 5 * scale
        case .code, .raw:
            base = fontFamily.nativeFont(ofSize: 12 * scale)
        case .tableRow(let header, _):
            base = tableFont(header: header)
            style.paragraphSpacing = 3 * scale
            style.paragraphSpacingBefore = startsTable && start > 0 ? 6 * scale : 0
            style.tabStops = table?.tabs ?? []
            style.defaultTabInterval = 32 * scale
        default:
            base = InterfaceMetrics.font(13)
        }
        let color: NSColor = block.quoteDepth > 0 || block.kind == .divider ? .secondaryLabelColor : .labelColor
        if !prefix.isEmpty { result.append(.init(string: prefix, attributes: [.font: base, .foregroundColor: color])) }
        if table?.leadsWithTab == true { result.append(.init(string: "\t", attributes: [.font: base])) }
        let bodyStart = result.length
        for span in block.spans {
            let inlineCode = span.emphasis.contains(.code)
            let font = spanFont(span, base: base)
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: span.isReference ? NSColor.secondaryLabelColor : color]
            if span.emphasis.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if inlineCode || block.kind == .code || block.kind == .raw { attributes[.backgroundColor] = NSColor.labelColor.withAlphaComponent(0.055) }
            let text = block.kind == .divider ? "────────────" : span.text
            result.append(.init(string: text, attributes: attributes))
        }
        for anchor in block.lineAnchors where anchor.bodyOffset < result.length - bodyStart {
            sourcePositions.append((bodyStart + anchor.bodyOffset, .init(line: anchor.line, offset: nil), nil))
        }
        for token in block.codeTokens where NSMaxRange(token.range) <= result.length - bodyStart {
            let color = EditorSyntaxColors.color(for: token.kind, palette: palette)
            result.addAttribute(.foregroundColor, value: color,
                range: .init(location: bodyStart + token.range.location, length: token.range.length))
        }
        let endsInNewline = block.kind != .divider && block.spans.last(where: { !$0.text.isEmpty })?.text.utf8.last == 10
        if result.length == start || !endsInNewline {
            result.append(.init(string: "\n", attributes: [.font: base]))
        }
        result.addAttribute(.paragraphStyle, value: style, range: .init(location: start, length: result.length - start))
    }

    @objc func goToSelectedSource() {
        guard canGoToSource, let generation = currentGeneration else { return }
        if let visibleStructure {
            if let source = visibleStructure.selectedSource { onSource?(source, generation) }
            return
        }
        let offset = reading.textView.selectedRange().location
        if let source = sourcePositions.last(where: { $0.displayOffset <= offset }) ?? sourcePositions.first {
            onSource?(source.source, generation)
        }
    }
}

/// Keep the original editor installed. Wide windows show both surfaces side
/// by side. In narrower windows they stack so neither column is squeezed.
@MainActor final class EditorDocumentViewport: NSView {
    private static let paneGap: CGFloat = 10
    private static let minimumColumnWidth: CGFloat = 350
    private(set) var preview: EditorDocumentPreviewPane?
    private let source: NSView
    private let surface: NativeTextEditorSurface
    private let sourceClip = NSView(), previewClip = NSView()
    private let transition = DisplayLinkedTransition()
    private var fraction: CGFloat = 0
    private var layingOut = false
    private var editorAppearance = BrowserAppearance.system
    var isPreviewAnimating: Bool { transition.isAnimating }
    var orientation: NSUserInterfaceLayoutOrientation {
        let minimumPairedWidth = 2 * InterfaceMetrics.points(Self.minimumColumnWidth) + Self.paneGap
        return bounds.width < minimumPairedWidth ? .vertical : .horizontal
    }
    override var isFlipped: Bool { true }
    private var paneMotion: BrowserMotionPreferences {
        (window?.contentViewController as? ToolWindowChrome)?.motion ?? InterfacePresentation.shared.motion
    }

    init(source: NSView, surface: NativeTextEditorSurface) {
        self.source = source; self.surface = surface
        super.init(frame: .zero)
        for clip in [sourceClip, previewClip] {
            clip.clipsToBounds = true
            addSubview(clip)
        }
        sourceClip.addSubview(source)
    }
    required init?(coder: NSCoder) { nil }

    func applyAppearance(_ value: BrowserAppearance) {
        guard editorAppearance != value else { return }
        finishPreviewTransition()
        editorAppearance = value
        appearance = value.nativeOverride
        needsDisplay = true
    }

    override var isOpaque: Bool { editorAppearance != .system }

    override func draw(_ dirtyRect: NSRect) {
        if isOpaque {
            NSColor.textBackgroundColor.setFill()
            dirtyRect.intersection(bounds).fill()
        }
        super.draw(dirtyRect)
    }

    func install(_ next: EditorDocumentPreviewPane?, animated: Bool) {
        let start = fraction, target: CGFloat = next == nil ? 0 : 1
        preview = next
        if let next {
            previewClip.subviews.first?.removeFromSuperview()
            previewClip.addSubview(next)
        }
        previewClip.setAccessibilityChildren(next.map { [$0] } ?? [])
        let motion = paneMotion
        guard animated, start != target, motion.allows(.panes), let window, window.isVisible,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            finishPreviewTransition(); return
        }
        let allocation = bounds.size, axis = orientation
        transition.animate(in: window, duration: motion.mode.paneDuration(closing: next == nil) * Double(abs(target - start)),
                           startsOnFirstFrame: true, update: { [weak self] progress in
            guard let self else { return }
            guard bounds.size == allocation, orientation == axis, paneMotion == motion,
                  !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
                finishPreviewTransition(); return
            }
            fraction = start + (target - start) * progress
            layoutPanes()
        }, completion: { [weak self] in self?.finishPreviewTransition() })
    }

    func finishPreviewTransition() {
        transition.cancel()
        fraction = preview == nil ? 0 : 1
        if preview == nil { previewClip.subviews.first?.removeFromSuperview() }
        layoutPanes()
    }

    override func layout() {
        super.layout()
        layoutPanes()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return preview == nil && hit?.isDescendant(of: previewClip) == true ? nil : hit
    }

    private func layoutPanes() {
        guard !layingOut else { return }
        layingOut = true
        defer { layingOut = false }
        let sideBySide = orientation == .horizontal
        let length = sideBySide ? bounds.width : bounds.height
        let gap = min(Self.paneGap, length)
        let pane = (length - gap) / 2
        let sourceLength = length - (pane + gap) * fraction
        let previewLength = pane * fraction
        let sourceSize = sideBySide ? NSSize(width: sourceLength, height: bounds.height)
            : NSSize(width: bounds.width, height: sourceLength)
        sourceClip.frame = .init(origin: .zero, size: sourceSize)
        previewClip.frame = sideBySide
            ? .init(x: length - previewLength, y: 0, width: previewLength, height: bounds.height)
            : .init(x: 0, y: length - previewLength, width: bounds.width, height: previewLength)
        if let presented = previewClip.subviews.first {
            presented.frame = sideBySide ? .init(x: 0, y: 0, width: pane, height: bounds.height)
                : .init(x: 0, y: previewLength - pane, width: bounds.width, height: pane)
        }
        // Clip live text during the slide, then reflow it only once at the
        // new width. Keep the logical source line visible across that reflow.
        let nativeSize = isPreviewAnimating && sideBySide ? bounds.size : sourceSize
        if source.frame.size != nativeSize {
            let anchor = source.frame.width != nativeSize.width || !isPreviewAnimating ? surface.scrollAnchor() : nil
            let x = surface.scrollView.contentView.bounds.minX
            source.frame = .init(origin: .zero, size: nativeSize)
            if let anchor {
                source.layoutSubtreeIfNeeded()
                surface.scroll(to: anchor, horizontalOffset: x)
            }
        }
    }
}
