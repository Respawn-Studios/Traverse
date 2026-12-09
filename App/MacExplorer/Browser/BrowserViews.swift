import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import LocalStorage
import QuickLookUI

@MainActor
func symbol(_ name: String, _ label: String) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: label)
}

@MainActor
final class StatusBarTextField: NSTextField, NSViewToolTipOwner {
    private var explicitToolTipValue: String?
    private var dynamicToolTipTag: NSView.ToolTipTag?

    override var toolTip: String? {
        get { explicitToolTipValue }
        set { explicitToolTipValue = newValue }
    }

    override func layout() {
        super.layout()
        refreshDynamicToolTipRect()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        refreshDynamicToolTipRect()
    }

    private func refreshDynamicToolTipRect() {
        if let dynamicToolTipTag { removeToolTip(dynamicToolTipTag) }
        guard bounds.width > 0, bounds.height > 0 else { dynamicToolTipTag = nil; return }
        dynamicToolTipTag = addToolTip(bounds, owner: self, userData: nil)
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        StatusTooltipCatalog.tooltip(for: stringValue, explicit: explicitToolTipValue) ?? ""
    }
}

@MainActor
func statusBarLabel(_ text: String, size: CGFloat = 12, color: NSColor = .secondaryLabelColor,
                    weight: NSFont.Weight = .regular) -> StatusBarTextField {
    let view = StatusBarTextField(labelWithString: text)
    InterfaceMetrics.setFont(view, base: .systemFont(ofSize: size, weight: weight))
    view.textColor = color
    view.lineBreakMode = .byTruncatingMiddle
    return view
}

@MainActor
func label(_ text: String, size: CGFloat = 13, color: NSColor = .labelColor,
           weight: NSFont.Weight = .regular) -> NSTextField {
    let view = NSTextField(labelWithString: text)
    InterfaceMetrics.setFont(view, base: .systemFont(ofSize: size, weight: weight))
    view.textColor = color
    view.lineBreakMode = .byTruncatingMiddle
    return view
}

@MainActor
func stack(_ views: [NSView], orientation: NSUserInterfaceLayoutOrientation,
           spacing: CGFloat = 8) -> NSStackView {
    let view = NSStackView(views: views)
    view.orientation = orientation
    view.distribution = .fill
    view.spacing = spacing
    view.alignment = orientation == .horizontal ? .centerY : .leading
    view.translatesAutoresizingMaskIntoConstraints = false
    return view
}

@MainActor
func pin(_ child: NSView, inside parent: NSView, inset: CGFloat = 0, belowTitlebar: Bool = false) {
    child.translatesAutoresizingMaskIntoConstraints = false
    parent.addSubview(child)
    NSLayoutConstraint.activate([
        child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
        child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
        child.topAnchor.constraint(equalTo: belowTitlebar ? parent.safeAreaLayoutGuide.topAnchor : parent.topAnchor, constant: inset),
        child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset)
    ])
}

@MainActor
enum FinderTagPalette {
    static let standardNames = ["Red", "Orange", "Yellow", "Green", "Blue", "Purple", "Gray"]
    private static var dotCache: [String: NSImage] = [:]

    static func color(for name: String) -> NSColor? {
        let index = FinderTagCatalogStore.shared.colorIndex(forTagNamed: name)
        if index > 0 {
            return FinderTagCatalogStore.nsColor(forColorIndex: index)
        }
        return nil
    }

    static func color(for item: FinderTagItem) -> NSColor {
        FinderTagCatalogStore.shared.color(for: item)
    }

    static func sidebarDotImage(for name: String, colorIndex: Int? = nil) -> NSImage {
        let resolvedIndex = colorIndex ?? FinderTagCatalogStore.shared.colorIndex(forTagNamed: name)
        let key = "\(name.lowercased())#\(resolvedIndex)"
        if let cached = dotCache[key] { return cached }
        let color = resolvedIndex > 0 ? FinderTagCatalogStore.nsColor(forColorIndex: resolvedIndex) : .systemGray
        let size = NSSize(width: 15, height: 15)
        let image = NSImage(size: size, flipped: false) { _ in
            let rect = NSRect(x: 2.5, y: 2.5, width: 10, height: 10)
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
            NSColor.black.withAlphaComponent(0.16).setStroke()
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.35, dy: 0.35))
            ring.lineWidth = 0.7
            ring.stroke()
            return true
        }
        image.isTemplate = false
        dotCache[key] = image
        return image
    }
}

@MainActor
final class FinderTagDotsView: NSView {
    private var colors: [NSColor] = [] { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    private let dotSize: CGFloat = 8
    private let overlap: CGFloat = 2.5

    func configure(tags: [String]) {
        let items = tags.map { FinderTagItem(name: $0, colorIndex: FinderTagCatalogStore.shared.colorIndex(forTagNamed: $0)) }
        configure(items: items)
    }

    func configure(items: [FinderTagItem]) {
        let resolved = items.map { FinderTagPalette.color(for: $0) }
        let capped = Array(resolved.prefix(3))
        colors = capped
        isHidden = capped.isEmpty
    }

    override var intrinsicContentSize: NSSize {
        guard !colors.isEmpty else { return .zero }
        let width = dotSize + CGFloat(colors.count - 1) * (dotSize - overlap) + 2
        return NSSize(width: width, height: dotSize + 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !colors.isEmpty else { return }
        let y = (bounds.height - dotSize) / 2
        for (index, color) in colors.enumerated() {
            let x = 1 + CGFloat(index) * (dotSize - overlap)
            let rect = NSRect(x: x, y: y, width: dotSize, height: dotSize)
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
            NSColor.white.withAlphaComponent(0.32).setStroke()
            let stroke = NSBezierPath(ovalIn: rect.insetBy(dx: 0.35, dy: 0.35))
            stroke.lineWidth = 0.65
            stroke.stroke()
        }
    }
}

@MainActor
final class FileNameCellView: NSTableCellView {
    let cutMarker = NSImageView()
    var nameTrailing: NSLayoutConstraint?
    private var badgeLabel: NSTextField?
    private var badgeTrailing: NSLayoutConstraint?
    private var nameToBadge: NSLayoutConstraint?
    private var tagDots: FinderTagDotsView?
    private var tagDotsTrailing: NSLayoutConstraint?
    private var nameToTagDots: NSLayoutConstraint?
    #if DEBUG
    private(set) static var createdCells = 0
    private(set) static var createdCutMarkers = 0
    #endif

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        #if DEBUG
        Self.createdCells += 1; Self.createdCutMarkers += 1
        #endif
        cutMarker.image = BrowserCellSymbols.image(.cut)
        cutMarker.contentTintColor = .labelColor
        cutMarker.translatesAutoresizingMaskIntoConstraints = false
        cutMarker.isHidden = true
        addSubview(cutMarker)
        NSLayoutConstraint.activate([
            cutMarker.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            cutMarker.centerYAnchor.constraint(equalTo: centerYAnchor),
            cutMarker.widthAnchor.constraint(equalToConstant: 12).interfaceScaled,
            cutMarker.heightAnchor.constraint(equalToConstant: 12).interfaceScaled
        ])
    }

    required init?(coder: NSCoder) { nil }

    func showCutMarker(_ visible: Bool) {
        cutMarker.isHidden = !visible
        updateTrailingAccessories()
    }

    func showNameBadge(_ text: String?, color: NSColor? = nil) {
        guard let text else {
            if let badgeLabel, !badgeLabel.isHidden {
                badgeLabel.isHidden = true
                updateTrailingAccessories()
            }
            return
        }
        if badgeLabel == nil, let textField {
            let note = label("", size: 10, color: .secondaryLabelColor)
            InterfaceMetrics.setFont(note, base: .monospacedSystemFont(ofSize: 10, weight: .semibold))
            note.translatesAutoresizingMaskIntoConstraints = false
            note.setAccessibilityHidden(true)
            note.setContentCompressionResistancePriority(.required, for: .horizontal)
            addSubview(note)
            let trailing = note.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6)
            NSLayoutConstraint.activate([trailing, note.centerYAnchor.constraint(equalTo: centerYAnchor)])
            badgeLabel = note; badgeTrailing = trailing
            nameToBadge = textField.trailingAnchor.constraint(equalTo: note.leadingAnchor, constant: -6)
        }
        badgeLabel?.textColor = color ?? .secondaryLabelColor
        badgeLabel?.stringValue = text
        badgeLabel?.isHidden = false
        nameTrailing?.isActive = false
        nameToBadge?.isActive = true
        updateTrailingAccessories()
    }

    func showFinderTags(_ tags: [String]) {
        let items = tags.map { FinderTagItem(name: $0, colorIndex: FinderTagCatalogStore.shared.colorIndex(forTagNamed: $0)) }
        showFinderTagItems(items)
    }

    func showFinderTagItems(_ items: [FinderTagItem]) {
        guard !items.isEmpty else {
            if let tagDots, !tagDots.isHidden {
                tagDots.configure(items: [])
                updateTrailingAccessories()
            }
            return
        }
        if tagDots == nil, let textField {
            let dots = FinderTagDotsView()
            dots.translatesAutoresizingMaskIntoConstraints = false
            dots.setAccessibilityHidden(true)
            dots.setContentCompressionResistancePriority(.required, for: .horizontal)
            dots.setContentHuggingPriority(.required, for: .horizontal)
            addSubview(dots)
            let trailing = dots.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6)
            NSLayoutConstraint.activate([trailing, dots.centerYAnchor.constraint(equalTo: centerYAnchor)])
            tagDots = dots
            tagDotsTrailing = trailing
            nameToTagDots = textField.trailingAnchor.constraint(equalTo: dots.leadingAnchor, constant: -6)
        }
        tagDots?.configure(items: items)
        updateTrailingAccessories()
    }

    private func updateTrailingAccessories() {
        let baseOffset: CGFloat = cutMarker.isHidden ? -6 : -23
        let hasBadge = badgeLabel?.isHidden == false
        let hasTags = tagDots?.isHidden == false
        badgeTrailing?.constant = baseOffset
        if hasTags {
            let badgeExtra: CGFloat = hasBadge ? (badgeLabel?.intrinsicContentSize.width ?? 16) + 6 : 0
            tagDotsTrailing?.constant = baseOffset - badgeExtra
            nameTrailing?.isActive = false
            nameToBadge?.isActive = false
            nameToTagDots?.isActive = true
        } else if hasBadge {
            nameTrailing?.isActive = false
            nameToTagDots?.isActive = false
            nameToBadge?.isActive = true
        } else {
            nameToTagDots?.isActive = false
            nameToBadge?.isActive = false
            nameTrailing?.constant = baseOffset
            nameTrailing?.isActive = true
        }
    }
}

/// Local and remote tables share native name/icon geometry. The caller supplies
/// presentation metadata only; creating a cell never inspects a file or server.
@MainActor enum FileTableCell {
    static func view(in table: NSTableView, column: String) -> NSTableCellView {
        let identifier = NSUserInterfaceItemIdentifier("cell.\(column)")
        if let cell = table.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView { return cell }
        let cell = column == "name" ? FileNameCellView() : NSTableCellView()
        cell.identifier = identifier
        let text = label(""); text.translatesAutoresizingMaskIntoConstraints = false
        cell.textField = text; cell.addSubview(text)
        var leading = cell.leadingAnchor, inset: CGFloat = 2
        if column == "name" {
            let icon = NSImageView(); icon.translatesAutoresizingMaskIntoConstraints = false
            icon.setAccessibilityHidden(true); cell.imageView = icon; cell.addSubview(icon)
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 18).interfaceScaled,
                icon.heightAnchor.constraint(equalToConstant: 18).interfaceScaled
            ])
            leading = icon.trailingAnchor; inset = 8
        }
        let trailing = text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6)
        (cell as? FileNameCellView)?.nameTrailing = trailing
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: leading, constant: inset), trailing,
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    static func remote(in table: NSTableView, column: String, text: String, role: FileIconRole?,
                       opening: FileOpeningAppearance = .ordinary, cut: Bool = false) -> NSTableCellView {
        let cell = view(in: table, column: column)
        cell.textField?.stringValue = text
        cell.textField?.textColor = column == "name" ? .labelColor : .secondaryLabelColor
        cell.textField?.alignment = column == "size" ? .right : .left
        cell.imageView?.image = role.flatMap { FileOpeningSymbol.image(role: $0, appearance: opening) }
        cell.imageView?.contentTintColor = FileOpeningSymbol.tint(opening, directory: role == .directory)
        if let name = cell as? FileNameCellView {
            name.showCutMarker(cut); name.showNameBadge(nil); name.showFinderTags([])
        }
        cell.alphaValue = 1; cell.toolTip = opening.explanation; cell.setAccessibilityLabel(text)
        cell.setAccessibilityHelp(cut ? "Cut: ready to move when pasted in this connection." : opening.explanation)
        return cell
    }
}

@MainActor
class FileTableView: NSTableView, NSMenuItemValidation, FileColumnSizingTable {
    let columnSizing = FileColumnSizing()
    private let pointerSelection = BrowserPointerSelection()
    private let nameClick = SelectedNameClickRename()
    var nameClickRenameEnabled: (() -> Bool)?
    var marquee: TableMarqueeSelection?
    private var marqueeOwnsMouseSequence = false
    private(set) var marqueeRevision: UInt64 = 0
    var onSummaryPointer: ((NSPoint?) -> Void)?
    private var summaryTracking: NSTrackingArea?

    override func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        BrowserPointerSelection.isControlCopyDrag(NSEvent.modifierFlags, controlAliases: behavior.controlAliasesEnabled)
            || super.ignoreModifierKeys(for: session)
    }

    override func mouseDown(with event: NSEvent) {
        nameClick.begin(event, table: self, revision: marqueeRevision, currentRevision: { [weak self] in self?.marqueeRevision ?? 0 },
            enabled: nameClickRenameEnabled?() == true, action: { [weak self] in
                guard let self, commandValidation?(#selector(BrowserViewController.renameSelection(_:))) != false else { return }; onRename?()
            })
        let adapted = pointerSelection.begin(event, in: self, behavior: behavior, isEditingText: currentEditor() != nil)
        marqueeOwnsMouseSequence = marquee?.begin(with: adapted) == true
        if !marqueeOwnsMouseSequence { super.mouseDown(with: adapted) }
    }
    override func mouseDragged(with event: NSEvent) {
        nameClick.cancel()
        let adapted = pointerSelection.continuing(event, in: self)
        if marqueeOwnsMouseSequence { marquee?.drag(with: adapted) } else { super.mouseDragged(with: adapted) }
    }
    override func mouseUp(with event: NSEvent) {
        let adapted = pointerSelection.continuing(event, in: self)
        if marqueeOwnsMouseSequence { marqueeOwnsMouseSequence = false; marquee?.end(with: adapted) } else { super.mouseUp(with: adapted) }
    }

    /// Returns the table's visible body rect excluding clip-view content insets and any overlapping column header.
    func unobstructedVisibleContentRect() -> NSRect {
        var rect = visibleRect
        if let clip = enclosingScrollView?.contentView {
            let insets = clip.contentInsets
            let clipBody = NSRect(
                x: clip.bounds.minX + insets.left,
                y: clip.bounds.minY + insets.top,
                width: max(0, clip.bounds.width - insets.left - insets.right),
                height: max(0, clip.bounds.height - insets.top - insets.bottom)
            )
            rect = rect.intersection(convert(clipBody, from: clip))
        }
        if let header = headerView, !header.isHidden {
            let headerInSelf = convert(header.bounds, from: header)
            if rect.minY < headerInSelf.maxY {
                let delta = headerInSelf.maxY - rect.minY
                rect.origin.y = headerInSelf.maxY
                rect.size.height = max(0, rect.size.height - delta)
            }
        }
        return rect.isNull ? .zero : rect
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let summaryTracking { removeTrackingArea(summaryTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area); summaryTracking = area
    }
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        if let hit = window?.contentView?.hitTest(event.locationInWindow),
           !(hit === self || hit.isDescendant(of: self)) {
            onSummaryPointer?(nil)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        guard unobstructedVisibleContentRect().contains(local) else {
            onSummaryPointer?(nil)
            return
        }
        onSummaryPointer?(local)
    }
    override func scrollWheel(with event: NSEvent) {
        onSummaryPointer?(nil)
        super.scrollWheel(with: event)
    }
    override func mouseExited(with event: NSEvent) { super.mouseExited(with: event); onSummaryPointer?(nil) }
    override func reloadData() {
        nameClick.cancel(); pointerSelection.cancel(); marquee?.cancel(restore: false); marqueeRevision &+= 1
        onSummaryPointer?(nil); super.reloadData()
    }
    override func noteNumberOfRowsChanged() {
        nameClick.cancel(); pointerSelection.cancel(); marquee?.cancel(restore: false); marqueeRevision &+= 1; super.noteNumberOfRowsChanged()
    }
    override func layout() { super.layout(); columnSizing.fit(self); marquee?.layout() }
    override func viewDidMoveToWindow() { pointerSelection.cancel(); super.viewDidMoveToWindow(); marquee?.bindWindow() }

    var onShortcut: ((NSEvent) -> Bool)?
    var onDragVisibleRowsChanged: (() -> Void)?
    var onFileDragExited: (() -> Void)?
    var behavior = BrowserBehaviorPreferences.explorer {
        didSet { if behavior != oldValue { pointerSelection.cancel(); marquee?.cancel(restore: false) } }
    }
    override func resignFirstResponder() -> Bool { pointerSelection.cancel(); return super.resignFirstResponder() }
    var explorerKeysEnabled: Bool {
        get { behavior == .explorer }
        set { behavior = newValue ? .explorer : .mac }
    }
    var onOpen: (() -> Void)?
    var onBack: (() -> Void)?
    var onCopy: (() -> Void)?
    var onCut: (() -> Void)?
    var onPaste: (() -> Void)?
    var onRename: (() -> Void)?
    var onTrash: (() -> Void)?
    var onPermanentDelete: (() -> Void)?
    var onQuickLook: (() -> Void)?
    var onUndo: (() -> Void)?
    weak var quickLookController: BrowserQuickLookController?
    var commandValidation: ((Selector?) -> Bool)?
    var contextMenuProvider: (() -> NSMenu?)?

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onDragVisibleRowsChanged?()
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        onFileDragExited?()
    }

    override func wantsPeriodicDraggingUpdates() -> Bool { true }

    override func keyDown(with event: NSEvent) {
        nameClick.cancel()
        if event.keyCode == 53, marquee?.isArmedOrActive == true {
            marquee?.cancel(restore: true)
            return
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if (event.keyCode == 51 && modifiers == [.command, .option])
            || (event.keyCode == 117 && modifiers == .shift) {
            onPermanentDelete?()
            return
        }
        if let onShortcut {
            if onShortcut(event) { return }
            if event.keyCode == 53, modifiers.isEmpty, allowsEmptySelection, numberOfSelectedRows > 0 {
                deselectAll(nil); return
            }
            super.keyDown(with: event); return
        }
        if event.keyCode == 53, modifiers.isEmpty, allowsEmptySelection, numberOfSelectedRows > 0 {
            deselectAll(nil); return
        }
        if let action = behavior.fileAction(for: event) {
            switch action {
            case .open: onOpen?()
            case .rename: onRename?()
            case .back: onBack?()
            case .trash: onTrash?()
            case .quickLook: onQuickLook?()
            }
            return
        }
        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) { onCopy?() }
    @objc func cut(_ sender: Any?) { onCut?() }
    @objc func paste(_ sender: Any?) { onPaste?() }
    @objc func undo(_ sender: Any?) { onUndo?() }
    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { quickLookController?.acceptsControl == true }
    }
    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { quickLookController?.beginControl(panel) }
    }
    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { quickLookController?.endControl(panel) }
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool { commandValidation?(item.action) ?? true }

    override func menu(for event: NSEvent) -> NSMenu? {
        // NSWindow can ask for a Control-primary menu before mouseDown. The
        // Explorer alias must reach native selection without context mutation.
        if BrowserPointerSelection.isSelectionAlias(event, in: self, behavior: behavior,
            isEditingText: currentEditor() != nil) { return nil }
        // Right-clicks can arrive while another window/app is key. An explicit
        // file context request must target this visible browser before native
        // command validation; hidden verification views stay hidden.
        if let window, window.isVisible {
            if !NSApplication.shared.isActive { NSApplication.shared.activate(ignoringOtherApps: true) }
            window.makeKeyAndOrderFront(nil)
        }
        window?.makeFirstResponder(self)
        let clicked = row(at: convert(event.locationInWindow, from: nil))
        if clicked < 0 {
            deselectAll(nil)
        } else if !selectedRowIndexes.contains(clicked) {
            selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
        }
        return contextMenuProvider?() ?? super.menu(for: event)
    }
}

@MainActor
class ActionButton: NSButton {
    var actionHandler: (() -> Void)?
    var microHoverScale = false
    private var hoverTracking: NSTrackingArea?

    convenience init(title: String, image: NSImage? = nil, action: @escaping () -> Void) {
        self.init(frame: .zero)
        self.title = title
        self.image = image
        self.imagePosition = image == nil ? .noImage : .imageLeading
        self.bezelStyle = .rounded
        self.target = self
        self.action = #selector(invoke(_:))
        self.actionHandler = action
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard microHoverScale else { return }
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area); hoverTracking = area
    }

    override var isEnabled: Bool {
        didSet {
            if !isEnabled { resetMicroScale() }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { resetMicroScale() }
    }

    private func resetMicroScale() {
        guard let layer else { return }
        layer.removeAnimation(forKey: "actionMicroScale")
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        applyMicroScale(hovered: true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        applyMicroScale(hovered: false)
    }

    private func applyMicroScale(hovered: Bool) {
        guard microHoverScale, isEnabled else { return }
        let motion = InterfacePresentation.shared.motion
        let allow = motion.allows(.microAnimations) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        wantsLayer = true
        guard let layer else { return }
        let cx = bounds.midX, cy = bounds.midY
        let s = (hovered && allow) ? CGFloat(1.0 + 0.08 * motion.mode.distanceScale) : 1.0
        var target = CATransform3DMakeTranslation(cx, cy, 0)
        target = CATransform3DConcat(CATransform3DMakeScale(s, s, 1), target)
        target = CATransform3DConcat(CATransform3DMakeTranslation(-cx, -cy, 0), target)
        let from = layer.presentation()?.transform ?? layer.transform
        layer.removeAnimation(forKey: "actionMicroScale")
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.transform = target
        CATransaction.commit()
        if allow {
            let anim = CABasicAnimation(keyPath: "transform")
            anim.fromValue = from; anim.toValue = target
            anim.duration = 0.12 * motion.mode.durationScale
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(anim, forKey: "actionMicroScale")
        }
    }

    @objc private func invoke(_ sender: Any?) { actionHandler?() }
}

@MainActor
final class BrowserKeyboardButton: ActionButton {
    override var acceptsFirstResponder: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
}

/// Native path truncation and keyboard accessibility, with Explorer's familiar
/// click-on-unused-address-space to edit. No URL/icon filesystem resolution.
@MainActor
final class ExplorerPathControl: CollapsingPathControl {
    var onEdit: (() -> Void)?
    override var trailingEditFraction: CGFloat { 0.10 }
    private var firstClickWasCurrentComponent = false

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let pathCell = cell as? NSPathCell else { super.mouseDown(with: event); return }
        let component = pathCell.pathComponentCell(at: point, withFrame: bounds, in: self)
        let isCurrent = component != nil && component === pathCell.pathComponentCells.last
        if event.clickCount == 1 { firstClickWasCurrentComponent = isCurrent }
        if component == nil || (event.clickCount == 2 && firstClickWasCurrentComponent && isCurrent) {
            onEdit?()
        } else {
            super.mouseDown(with: event)
        }
    }
}

@MainActor
final class AddressSurfaceView: NSView {
    var onEdit: (() -> Void)?
    let editPathButton = NSButton()
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        editPathButton.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: "Edit folder path")
        editPathButton.isBordered = false
        editPathButton.bezelStyle = .recessed
        editPathButton.toolTip = "Edit folder path (⌘L)"
        editPathButton.setAccessibilityLabel("Edit folder path")
        editPathButton.target = self
        editPathButton.action = #selector(editPath(_:))
        editPathButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(editPathButton)
        NSLayoutConstraint.activate([
            editPathButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            editPathButton.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            editPathButton.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            editPathButton.widthAnchor.constraint(equalToConstant: 22).interfaceScaled
        ])
    }
    required init?(coder: NSCoder) { nil }
    private var isEditingPath = false
    private var isHovered = false
    private var hoverTracking: NSTrackingArea?

    func setEditing(_ editing: Bool) {
        isEditingPath = editing
        editPathButton.setAccessibilityLabel(editing ? "Show folder breadcrumbs" : "Edit folder path")
        editPathButton.toolTip = editing ? "Show folder breadcrumbs (Escape)" : "Edit folder path (⌘L)"
        editPathButton.contentTintColor = editing ? InterfaceAccent.nativeColor : nil
        needsDisplay = true
    }
    func installAddressControl(_ control: NSView) {
        control.translatesAutoresizingMaskIntoConstraints = false
        addSubview(control, positioned: .below, relativeTo: editPathButton)
        NSLayoutConstraint.activate([
            control.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            control.trailingAnchor.constraint(equalTo: editPathButton.leadingAnchor, constant: -2),
            control.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            control.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)
        ])
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverTracking = area
    }
    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }
    @objc private func editPath(_ sender: Any?) { onEdit?() }
    var isGlassEnabled = false { didSet { needsDisplay = true } }
    var themeStyle: TraverseResolvedSurfaceStyle? { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let insetRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let shape = NSBezierPath(roundedRect: insetRect, xRadius: 7, yRadius: 7)
        let translucent = BrowserMaterialPolicy.glassEnabled(style: .glass, enabled: isGlassEnabled,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let fill: NSColor
        if translucent {
            fill = (themeStyle?.tintColor ?? NSColor.textBackgroundColor).withAlphaComponent(0.22)
        } else if let style = themeStyle, style.tintColor != nil {
            let shift = dark ? NSColor.black : NSColor.white
            fill = style.opaqueColor.blended(withFraction: dark ? 0.14 : 0.25, of: shift) ?? style.opaqueColor
        } else {
            fill = .textBackgroundColor
        }
        fill.setFill()
        shape.fill()
        if translucent {
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let topRim = NSBezierPath()
            topRim.move(to: NSPoint(x: insetRect.minX + 7, y: insetRect.maxY - 0.5))
            topRim.line(to: NSPoint(x: insetRect.maxX - 7, y: insetRect.maxY - 0.5))
            NSColor.white.withAlphaComponent(dark ? 0.14 : 0.42).setStroke()
            topRim.lineWidth = 1
            topRim.stroke()
        }
        let borderColor: NSColor = if isEditingPath {
            InterfaceAccent.nativeColor.withAlphaComponent(0.65)
        } else if isHovered {
            InterfaceAccent.nativeColor.withAlphaComponent(0.35)
        } else {
            .separatorColor
        }
        borderColor.setStroke()
        shape.lineWidth = 1
        shape.stroke()
    }
}

/// Retain the native search editor, clear button and scope menu on Glass.
@MainActor
final class BrowserToolbarSearchField: NSSearchField {
    override class var cellClass: AnyClass? {
        get { BrowserToolbarSearchCell.self }
        set { super.cellClass = newValue }
    }

    private var solidChrome: (bordered: Bool, bezeled: Bool, background: Bool)?
    private var isHovered = false
    private var hoverTracking: NSTrackingArea?
    var isGlassEnabled = false {
        didSet {
            guard oldValue != isGlassEnabled else { return }
            if isGlassEnabled {
                solidChrome = (isBordered, isBezeled, drawsBackground)
                isBezeled = false; isBordered = false; drawsBackground = false
            } else if let solidChrome {
                isBordered = solidChrome.bordered; isBezeled = solidChrome.bezeled
                drawsBackground = solidChrome.background
                self.solidChrome = nil
            }
            needsDisplay = true
        }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverTracking = area
    }
    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }
    var themeStyle: TraverseResolvedSurfaceStyle? { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        if isGlassEnabled {
            let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
            let radius = max(0, rect.height / 2)
            let capsule = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            let translucent = BrowserMaterialPolicy.glassEnabled(style: .glass, enabled: isGlassEnabled,
                reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
                increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
            let fill = translucent
                ? (themeStyle?.tintColor ?? NSColor.textBackgroundColor).withAlphaComponent(0.22)
                : (themeStyle?.opaqueColor ?? .textBackgroundColor)
            fill.setFill()
            capsule.fill()
            if translucent, rect.width > 2 * radius + 2 {
                let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                let topRim = NSBezierPath()
                topRim.move(to: NSPoint(x: rect.minX + radius, y: rect.maxY - 0.5))
                topRim.line(to: NSPoint(x: rect.maxX - radius, y: rect.maxY - 0.5))
                NSColor.white.withAlphaComponent(dark ? 0.14 : 0.42).setStroke()
                topRim.lineWidth = 1
                topRim.stroke()
            }
            let borderColor: NSColor = if currentEditor() != nil {
                InterfaceAccent.nativeColor.withAlphaComponent(0.65)
            } else if isHovered {
                InterfaceAccent.nativeColor.withAlphaComponent(0.35)
            } else {
                .separatorColor
            }
            borderColor.setStroke()
            capsule.lineWidth = 1
            capsule.stroke()
        }
        super.draw(dirtyRect)
    }

    override var focusRingMaskBounds: NSRect { isGlassEnabled ? bounds : super.focusRingMaskBounds }

    override func drawFocusRingMask() {
        if isGlassEnabled { glassCapsule().fill() }
        else { super.drawFocusRingMask() }
    }

    private func glassCapsule() -> NSBezierPath {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = max(0, rect.height / 2)
        return NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    }
}

@MainActor
private final class BrowserToolbarSearchCell: NSSearchFieldCell {
    override func searchTextRect(forBounds rect: NSRect) -> NSRect {
        var result = super.searchTextRect(forBounds: rect)
        var start = result.minX
        var end = result.maxX
        for button in [searchButtonRect(forBounds: rect), cancelButtonRect(forBounds: rect)] where !button.isEmpty {
            if button.midX < rect.midX { start = max(start, button.maxX + 2) }
            else { end = min(end, button.minX - 2) }
        }
        result.origin.x = start
        result.size.width = max(0, end - start)
        if let font {
            let height = min(result.height, ceil(font.ascender - font.descender + font.leading))
            result.origin.y += (result.height - height) / 2
            result.size.height = height
        }
        return result
    }

    // Borderless AppKit fields otherwise place the editor over the whole
    // control, including the search icon and the clear button.
    override func select(withFrame rect: NSRect, in controlView: NSView, editor: NSText, delegate: Any?, start: Int, length: Int) {
        let frame = isBezeled || isBordered ? rect : searchTextRect(forBounds: rect)
        super.select(withFrame: frame, in: controlView, editor: editor, delegate: delegate, start: start, length: length)
    }

    override func edit(withFrame rect: NSRect, in controlView: NSView, editor: NSText, delegate: Any?, event: NSEvent?) {
        let frame = isBezeled || isBordered ? rect : searchTextRect(forBounds: rect)
        super.edit(withFrame: frame, in: controlView, editor: editor, delegate: delegate, event: event)
    }
}

/// Use native font line metrics for the same rectangle in display, editing and
/// selection. The field's visual height can change without a baseline offset.
@MainActor
final class VerticallyCenteredTextFieldCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        var result = super.drawingRect(forBounds: rect)
        let lineHeight = NSLayoutManager().defaultLineHeight(for: font ?? .systemFont(ofSize: NSFont.systemFontSize))
        let height = min(result.height, ceil(lineHeight))
        result.origin.y += (result.height - height) / 2
        result.size.height = height
        return result
    }

    override func titleRect(forBounds rect: NSRect) -> NSRect { drawingRect(forBounds: rect) }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        super.drawInterior(withFrame: drawingRect(forBounds: cellFrame), in: controlView)
    }

    override func edit(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText,
                       delegate: Any?, event: NSEvent?) {
        super.edit(withFrame: drawingRect(forBounds: rect), in: controlView, editor: textObj, delegate: delegate, event: event)
    }

    override func select(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText,
                         delegate: Any?, start selStart: Int, length selLength: Int) {
        super.select(withFrame: drawingRect(forBounds: rect), in: controlView, editor: textObj,
                     delegate: delegate, start: selStart, length: selLength)
    }
}

@MainActor
final class BrowserAddressRow: NSView {
    var drawsSolidBackground = true { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        if drawsSolidBackground {
            NSColor.controlBackgroundColor.setFill()
            bounds.intersection(dirtyRect).fill()
        }
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }
}

@MainActor
final class SidebarNode: NSObject {
    enum Action: Equatable {
        case openTrash
        case openFinderTag(String)
        case openSavedGoogleDrive(GoogleDriveAccountVault.SavedShortcut)
        case openSavedOneDrive(OneDriveSavedSignIn.SavedShortcut)
        case openSavedDropbox(DropboxSavedConnection.SavedShortcut)
        case openSavedWebDAV(WebDAVSavedConnections.SavedShortcut)
        case openSavedSeafile(SeafileSavedConnection.SavedShortcut)
        case openSavedS3(S3SavedConnection.SavedShortcut)
        case openSavedKDriveAPI(KDriveSavedConnection.SavedShortcut)
        case openSavedPCloudAPI(PCloudRESTSavedConnection.SavedShortcut)
        case openSavedKoofrAPI(KoofrRESTSavedConnection.SavedShortcut)
    }
    let acceptsFolderPins: Bool
    var title: String
    let location: BrowserLocation?
    let icon: String
    let group: Bool
    let connectionTarget: BrowserConnectionIdentity?
    let serverBookmark: WorkspaceConnectionBookmark?
    var detail: String?
    let remotePin: UUID?
    let action: Action?
    let syncedDrive: MacSyncedCloudDrive?
    var customSymbolName: String?
    var customIcon: SidebarCustomIcon?
    var customTintColor: NSColor?
    var customizationKey: String?
    var children: [SidebarNode]?
    var loading = false
    var task: Task<Void, Never>?

    init(_ title: String, location: BrowserLocation? = nil, icon: String = "folder",
         group: Bool = false, acceptsFolderPins: Bool = false, children: [SidebarNode]? = nil,
         connectionTarget: BrowserConnectionIdentity? = nil, detail: String? = nil, remotePin: UUID? = nil,
         serverBookmark: WorkspaceConnectionBookmark? = nil, action: Action? = nil, syncedDrive: MacSyncedCloudDrive? = nil) {
        self.title = title
        self.location = location
        self.icon = icon
        self.group = group
        self.connectionTarget = connectionTarget; self.detail = detail
        self.serverBookmark = serverBookmark
        self.remotePin = remotePin
        self.action = action
        self.syncedDrive = syncedDrive
        self.acceptsFolderPins = acceptsFolderPins
        self.children = children
    }
}

@MainActor
final class SidebarBackgroundHostView: NSView {
    var onEmptySpaceMenu: (() -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? {
        onEmptySpaceMenu?()
    }
}

struct OrderedRows: Sendable {
    var entries: [FileEntry]
    var rowsByURL: [URL: Int]
    var onlineOnlyCount = 0
}

actor RowOrdering {
    func order(_ entries: [FileEntry], sort: DirectorySort, filter: String,
               availability: BrowserTab.AvailabilityFilter = .all) throws -> OrderedRows {
        try Task.checkCancellation()
        let ordered = try orderedEntries(entries, sort: sort, filter: filter,
                                         availability: availability,
                                         checkCancellation: { try Task.checkCancellation() })
        try Task.checkCancellation()
        var lookup: [URL: Int] = [:]
        var onlineOnlyCount = 0
        lookup.reserveCapacity(ordered.count)
        for (index, entry) in ordered.enumerated() {
            if index % 256 == 0 { try Task.checkCancellation() }
            lookup[entry.url] = index
            if entry.isDataless { onlineOnlyCount += 1 }
        }
        try Task.checkCancellation()
        return OrderedRows(entries: ordered, rowsByURL: lookup, onlineOnlyCount: onlineOnlyCount)
    }
}

@MainActor
extension BrowserBehaviorPreferences {
    func fileAction(for event: NSEvent) -> FileAction? {
        let key: FileKey
        switch event.keyCode {
        case 36, 76: key = .returnKey
        case 51: key = .backspace
        case 120: key = .function2
        case 117: key = .forwardDelete
        case 49: key = .space
        default: return nil
        }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        var modifiers: Modifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        return action(for: key, modifiers: modifiers)
    }
}
