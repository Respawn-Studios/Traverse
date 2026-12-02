import AppKit

/// Read-only rows from the prepared draft. Expansion, selection and scrolling
/// belong to this preview, independently of folding in the source editor.
@MainActor final class EditorStructureOutline: NSOutlineView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    enum Disclosure: Int, CaseIterable {
        case expandAll, collapseAll
        var title: String { self == .expandAll ? "Expand All Branches" : "Collapse All Branches" }
    }

    private struct Part: Hashable {
        let label: String?
        let occurrence: Int
    }

    private final class Row {
        let path: [Part]
        let block: EditorDocumentPreview.Block
        let label: String
        weak var parent: Row?
        var children: [Row] = []
        var filteredChildren: [Row]?
        var match: NSRange?
        var matchesFilter = false

        init(path: [Part], block: EditorDocumentPreview.Block, parent: Row?) {
            self.path = path; self.block = block; self.parent = parent
            label = block.spans.map(\.text).joined()
        }

        var position: EditorDocumentPreviewPane.SourcePosition? {
            block.sourceLine.map { .init(line: $0, offset: block.sourceOffset) }
        }
        var visibleChildren: [Row] { filteredChildren ?? children }
        var matchesBranch: Bool { matchesFilter || filteredChildren?.isEmpty == false }
    }

    private struct Viewport {
        let selection: [Part]?
        let origin: NSPoint?
        let top: [Part]?
        let topOffset: CGFloat
    }

    var onSelectionChange: (() -> Void)?
    var onOpen: (() -> Void)?
    var canUseSelectedValue: (() -> Bool)?
    var onCopyJSONPointer: (() -> Void)?
    var onRenameProperty: (() -> Void)?
    var canRenameProperty: (() -> Bool)?
    var selectedValueMenuItem: (() -> NSMenuItem?)?
    private var roots: [Row] = []
    private var rows: [Row] = []
    private var filteredRoots: [Row]?
    private var unfilteredViewport: Viewport?
    private var collapsed: Set<[Part]> = []
    private var installingRows = false
    private weak var lastFollowed: Row?
    private var lineChanges: EditorUnsavedLineChanges?
    private var findColor: NSColor
    private var selection: Row? { selectedRow >= 0 ? item(atRow: selectedRow) as? Row : nil }
    private(set) var filter = ""
    private(set) var filtersChangedLines = false
    private(set) var matchCount = 0
    var hasActiveFilter: Bool { !filter.isEmpty || filtersChangedLines }
    var canFilterChangedLines: Bool { lineChanges != nil }
    var selectedSource: EditorDocumentPreviewPane.SourcePosition? { selection?.position }
    var selectedPropertyListBoolean: EditorPropertyListStructure.BooleanValue? { selection?.block.propertyListBoolean }
    var selectedJSONProperty: Int? {
        guard let selection, selection.block.jsonRole == .property else { return nil }
        return selection.block.sourceOffset
    }
    var selectedJSONPointerOffset: Int? {
        guard let selection, selection.block.jsonRole != nil else { return nil }
        return selection.block.sourceOffset
    }
    var hasSource: Bool { rows.contains { $0.position != nil } }

    init(title: String, findColor: NSColor) {
        self.findColor = findColor
        super.init(frame: .zero)
        let column = NSTableColumn(identifier: .init("structure-value"))
        column.minWidth = 120
        column.resizingMask = .autoresizingMask
        addTableColumn(column)
        outlineTableColumn = column
        columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        headerView = nil
        style = .plain
        backgroundColor = .clear
        rowSizeStyle = .custom
        intercellSpacing.height = 1
        autoresizingMask = [.width]
        dataSource = self; delegate = self
        target = self; doubleAction = #selector(openSelection)
        setAccessibilityLabel(title)
        setAccessibilityIdentifier("editor-preview-structure")
    }

    required init?(coder: NSCoder) { nil }

    private var viewport: Viewport {
        let origin = enclosingScrollView?.contentView.bounds.origin
        let top = origin.map { row(at: NSPoint(x: bounds.minX + 1, y: $0.y)) } ?? -1
        return .init(selection: selection?.path, origin: origin,
            top: top >= 0 ? (item(atRow: top) as? Row)?.path : nil,
            topOffset: top >= 0 ? (origin?.y ?? 0) - rect(ofRow: top).minY : 0)
    }

    func present(_ blocks: [EditorDocumentPreview.Block]) {
        let prior = viewport
        var parents: [Row] = []
        var occurrences: [[Part]: Int] = [:]
        roots.removeAll(keepingCapacity: true)
        rows.removeAll(keepingCapacity: true)
        for block in blocks {
            let depth: Int = if case .structure(let depth) = block.kind { depth } else { 0 }
            while parents.count > depth { parents.removeLast() }
            let parent = parents.last
            let label = block.spans.first.flatMap { $0.emphasis.contains(.stronglyEmphasized) ? $0.text : nil }
            let prefix = parent?.path ?? []
            let group = prefix + [Part(label: label, occurrence: 0)]
            let occurrence = occurrences[group, default: 0]
            occurrences[group] = occurrence + 1
            let row = Row(path: prefix + [Part(label: label, occurrence: occurrence)], block: block, parent: parent)
            if let parent { parent.children.append(row) } else { roots.append(row) }
            rows.append(row)
            parents.append(row)
        }
        rowHeight = ceil(InterfaceMetrics.points(23))
        indentationPerLevel = InterfaceMetrics.points(13)
        collapsed.formIntersection(rows.lazy.filter { !$0.children.isEmpty }.map(\.path))
        reload(preserving: prior)
    }

    func setFilter(_ value: String, changedLinesOnly: Bool? = nil) {
        let nextText = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextChanges = changedLinesOnly ?? filtersChangedLines
        guard nextText != filter || nextChanges != filtersChangedLines else { return }
        let prior = viewport
        if !hasActiveFilter { unfilteredViewport = prior }
        filter = nextText; filtersChangedLines = nextChanges
        reload(preserving: hasActiveFilter ? prior : unfilteredViewport ?? prior)
        if !hasActiveFilter { unfilteredViewport = nil }
    }

    func updateFindColor(_ color: NSColor) {
        guard findColor != color else { return }
        findColor = color
        let visibleMatches = IndexSet((0..<numberOfRows).filter { (item(atRow: $0) as? Row)?.match != nil })
        if !visibleMatches.isEmpty { reloadData(forRowIndexes: visibleMatches, columnIndexes: .init(integer: 0)) }
    }

    func canChangeDisclosure(_ action: Disclosure) -> Bool {
        guard !hasActiveFilter, canUseSelectedValue?() == true else { return false }
        if action == .expandAll { return !collapsed.isEmpty }
        return rows.contains { !$0.children.isEmpty && !collapsed.contains($0.path) }
    }

    func changeDisclosure(_ action: Disclosure) {
        guard canChangeDisclosure(action) else { return }
        let prior = viewport
        if action == .expandAll {
            collapsed.removeAll()
            reload(preserving: prior)
        } else {
            collapsed = Set(rows.lazy.filter { !$0.children.isEmpty }.map(\.path))
            reload(preserving: .init(selection: prior.selection.map { Array($0.prefix(1)) },
                origin: prior.origin, top: prior.top.map { Array($0.prefix(1)) }, topOffset: 0))
        }
    }

    func updateLineChanges(_ changes: EditorUnsavedLineChanges?, refreshingRows: Bool = true) {
        let previous = lineChanges
        lineChanges = changes
        guard refreshingRows, previous?.marks != changes?.marks else { return }
        if filtersChangedLines {
            reload(preserving: viewport)
            return
        }
        let changed = IndexSet((0..<numberOfRows).filter { index in
            guard let line = (item(atRow: index) as? Row)?.block.sourceLine else { return false }
            return Self.draftMark(on: line, in: previous) != Self.draftMark(on: line, in: changes)
        })
        if !changed.isEmpty { reloadData(forRowIndexes: changed, columnIndexes: .init(integer: 0)) }
    }

    private static func draftMark(on line: Int, in changes: EditorUnsavedLineChanges?) -> EditorUnsavedLineChanges.Kind? {
        let kind = changes?.kind(at: line - 1)
        return kind == .removed ? nil : kind
    }

    private func reload(preserving prior: Viewport) {
        installingRows = true
        defer { installingRows = false; onSelectionChange?() }
        deselectAll(nil)
        lastFollowed = nil
        matchCount = 0
        let filtering = hasActiveFilter
        for row in rows.reversed() {
            let admitsLine = row.position.map { !filtersChangedLines || Self.draftMark(on: $0.line, in: lineChanges) != nil } == true
            row.match = filter.isEmpty || !admitsLine ? nil
                : row.label.localizedStandardRange(of: filter).map { NSRange($0, in: row.label) }
            row.matchesFilter = filtering && admitsLine && (filter.isEmpty || row.match != nil)
            row.filteredChildren = filtering ? row.children.filter(\.matchesBranch) : nil
            if row.matchesFilter { matchCount += 1 }
        }
        filteredRoots = filtering ? roots.filter(\.matchesBranch) : nil
        reloadData()
        if filtering || collapsed.isEmpty {
            expandItem(nil, expandChildren: true)
        } else {
            for row in rows.reversed() where collapsed.contains(row.path) && isItemExpanded(row) { collapseItem(row) }
            for row in rows where !row.children.isEmpty && !collapsed.contains(row.path) { expandItem(row) }
        }
        if let path = prior.selection, let row = rows.first(where: { $0.path == path }) {
            let index = self.row(forItem: row)
            if index >= 0 { selectRowIndexes(.init(integer: index), byExtendingSelection: false) }
        }
        if let scroll = enclosingScrollView, var origin = prior.origin {
            if let path = prior.top, let row = rows.first(where: { $0.path == path }) {
                let index = self.row(forItem: row)
                if index >= 0 { origin.y = rect(ofRow: index).minY + prior.topOffset }
            }
            EditorTextViewport.scroll(scroll, to: origin)
        }
    }

    func selectMatch(forward: Bool) -> Bool {
        let visible = (0..<numberOfRows).filter { (item(atRow: $0) as? Row)?.matchesFilter == true }
        let next = forward ? visible.first { $0 > selectedRow } ?? visible.first
            : visible.last { $0 < selectedRow } ?? visible.last
        guard let next else { return false }
        selectRowIndexes(.init(integer: next), byExtendingSelection: false)
        scrollRowToVisible(next)
        return true
    }

    private func sourceRow(line: Int, offset: Int?) -> Row? {
        rows.last { row in
            guard let source = row.position else { return false }
            if let offset, let rowOffset = source.offset { return rowOffset <= offset }
            return source.line <= line
        } ?? rows.first { $0.position != nil }
    }

    func reveal(line: Int, offset: Int?) -> Bool {
        guard let target = sourceRow(line: line, offset: offset), !hasActiveFilter || target.matchesBranch else { return false }
        var ancestors: [Row] = [], parent = target.parent
        while let row = parent { ancestors.append(row); parent = row.parent }
        for row in ancestors.reversed() {
            if !isItemExpanded(row) { expandItem(row) }
        }
        let index = row(forItem: target)
        guard index >= 0 else { return false }
        selectRowIndexes(.init(integer: index), byExtendingSelection: false)
        scrollRowToVisible(index)
        return true
    }

    func resetFollow() { lastFollowed = nil }

    func follow(line: Int, offset: Int?) {
        var target = sourceRow(line: line, offset: offset)
        // Following scroll respects collapsed branches. An explicit Reveal can
        // open them, while passive scrolling only follows the visible ancestor.
        while let row = target, self.row(forItem: row) < 0 { target = row.parent }
        guard let target, target !== lastFollowed, let scroll = enclosingScrollView,
              !scroll.contentView.bounds.isEmpty else { return }
        lastFollowed = target
        let row = rect(ofRow: self.row(forItem: target))
        EditorTextViewport.scroll(scroll, to: .init(x: scroll.contentView.bounds.minX, y: row.minY))
    }

    override func keyDown(with event: NSEvent) {
        if [36, 76].contains(event.keyCode), event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           selectedSource != nil { openSelection() }
        else { super.keyDown(with: event) }
    }

    @objc private func openSelection() { onOpen?() }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0, (item(atRow: row) as? Row)?.position != nil,
              canUseSelectedValue?() == true else { return super.menu(for: event) }
        selectRowIndexes(.init(integer: row), byExtendingSelection: false)
        guard window?.makeFirstResponder(self) == true else { return nil }
        let menu = NSMenu()
        menu.addItem(BrowserMenus.item("Go to Source", #selector(openSelection), target: self))
        menu.addItem(BrowserMenus.item("Copy Row", #selector(copy(_:)), target: self))
        if onCopyJSONPointer != nil, selectedJSONPointerOffset != nil {
            menu.addItem(BrowserMenus.item("Copy JSON Pointer", #selector(copyPointer), target: self))
        }
        if canRenameProperty?() == true {
            menu.addItem(.separator())
            menu.addItem(BrowserMenus.item("Rename JSON Property…", #selector(renameProperty), target: self))
        }
        if let command = selectedValueMenuItem?() {
            menu.addItem(.separator())
            menu.addItem(command)
        }
        let disclosure = Disclosure.allCases.filter(canChangeDisclosure)
        if !disclosure.isEmpty {
            menu.addItem(.separator())
            for action in disclosure {
                let item = BrowserMenus.item(action.title, #selector(discloseBranches(_:)), target: self)
                item.tag = action.rawValue
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func discloseBranches(_ item: NSMenuItem) {
        if let action = Disclosure(rawValue: item.tag) { changeDisclosure(action) }
    }

    @objc private func copyPointer() { if selectedJSONPointerOffset != nil { onCopyJSONPointer?() } }

    @objc private func renameProperty() { if canRenameProperty?() == true { onRenameProperty?() } }

    @objc func copy(_ sender: Any?) {
        guard canUseSelectedValue?() == true, let selection, selection.position != nil else { return }
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        clipboard.setString(selection.label, forType: .string)
    }

    func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        ((item as? Row)?.visibleChildren ?? filteredRoots ?? roots).count
    }

    func outlineView(_ view: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? Row)?.visibleChildren ?? filteredRoots ?? roots)[index]
    }

    func outlineView(_ view: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Row)?.visibleChildren.isEmpty == false
    }

    func outlineView(_ view: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        (item as? Row)?.position != nil
    }

    func outlineView(_ view: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let row = item as? Row else { return nil }
        let id = NSUserInterfaceItemIdentifier("structure.value")
        let field = view.makeView(withIdentifier: id, owner: self) as? NSTextField ?? NSTextField(labelWithString: "")
        field.identifier = id
        field.lineBreakMode = .byTruncatingTail
        let body = NSMutableAttributedString()
        for span in row.block.spans {
            let font = NSFont.monospacedSystemFont(ofSize: InterfaceMetrics.points(12),
                weight: span.emphasis.contains(.stronglyEmphasized) ? .semibold : .regular)
            body.append(.init(string: span.text, attributes: [.font: font]))
        }
        if let match = row.match {
            body.addAttribute(.backgroundColor, value: EditorFindHighlights.attributedBackground(findColor), range: match)
        }
        let changeHelp: String?
        if let line = row.block.sourceLine, let mark = Self.draftMark(on: line, in: lineChanges) {
            body.insert(.init(string: "•  ", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: InterfaceMetrics.points(12), weight: .semibold),
                .foregroundColor: mark.interfaceTone.nativeTextColor]), at: 0)
            changeHelp = "Unsaved change on line \(line)."
        } else { changeHelp = nil }
        field.attributedStringValue = body
        field.toolTip = changeHelp.map { row.label + "\n" + $0 } ?? row.label
        field.setAccessibilityLabel(row.label)
        field.setAccessibilityHelp(changeHelp)
        return field
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        if !installingRows { onSelectionChange?() }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !installingRows, !hasActiveFilter, let row = notification.userInfo?["NSObject"] as? Row else { return }
        collapsed.insert(row.path)
        resetFollow()
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !installingRows, !hasActiveFilter, let row = notification.userInfo?["NSObject"] as? Row else { return }
        collapsed.remove(row.path)
        // Native disclosure only restores rows the user left expanded.
        for child in row.children where !child.children.isEmpty && !collapsed.contains(child.path) { expandItem(child) }
        resetFollow()
    }
}
