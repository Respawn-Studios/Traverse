import AppKit
import ExplorerCore
import FileOperations
import Foundation
import ImageIO
import LocalStorage
import UniformTypeIdentifiers

/// Pure native AppKit cascading Miller Columns file browser with draggable column
/// resize handles, Git status badges, and an async off-main Quick Preview & Metadata column.
@MainActor
final class MillerColumnsBrowserView: NSView {
    private static let defaultColumnWidth: CGFloat = 224
    private static let minColumnWidth: CGFloat = 150
    private static let maxColumnWidth: CGFloat = 480
    private static let previewColumnWidth: CGFloat = 272

    struct ColumnModel {
        let directoryURL: URL?
        var entries: [FileEntry]
        var selectedURL: URL?
    }

    let scrollView = NSScrollView()
    private let documentContainer = NSView()
    private var columnStack: [ColumnModel] = []
    private var columnViews: [MillerColumnPaneView] = []
    private var columnWidths: [Int: CGFloat] = [:]
    private let previewPane = MillerPreviewColumnView()
    private var activeColumnIndex: Int = 0
    private var childLoadTask: Task<Void, Never>?
    private var childLoadToken = UUID()
    private var showsExtensions = true
    private var showsHidden = false
    var tintsTaggedFolders = true {
        didSet {
            guard oldValue != tintsTaggedFolders else { return }
            for column in columnViews { column.tintsTaggedFolders = tintsTaggedFolders }
        }
    }
    private var cutURLs: Set<URL> = []

    var childDirectoryLoader: ((URL) async -> [FileEntry]?)?
    var gitBadgeForEntry: ((FileEntry) -> GitStatusBadge?)?
    var onSelectionChange: (() -> Void)?
    var onOpen: (() -> Void)?
    var onNavigateToDirectory: ((URL) -> Void)?
    var onQuickLook: (() -> Void)?
    var onProperties: (() -> Void)?
    var onTrash: (() -> Void)?
    var onRename: (() -> Void)?
    var onCopy: (() -> Void)?
    var onCut: (() -> Void)?
    var onPaste: (() -> Void)?
    var onUndo: (() -> Void)?
    var commandValidation: ((Selector?) -> Bool)?
    var onContextMenu: (() -> NSMenu?)?
    var onShortcut: ((NSEvent) -> Bool)?

    var activeTableView: NSView {
        if columnViews.indices.contains(activeColumnIndex) {
            return columnViews[activeColumnIndex].tableView
        }
        return scrollView
    }

    var selectedURLs: Set<URL> {
        Set(orderedSelectedURLs)
    }

    var orderedSelectedURLs: [URL] {
        guard columnViews.indices.contains(activeColumnIndex) else { return [] }
        return columnViews[activeColumnIndex].selectedURLs
    }

    func orderedSelectedURLs(upTo limit: Int) -> [URL] {
        Array(orderedSelectedURLs.prefix(max(0, limit)))
    }

    var selectedCount: Int {
        orderedSelectedURLs.count
    }

    var visibleEntries: [FileEntry] {
        guard columnStack.indices.contains(activeColumnIndex) else { return [] }
        return columnStack[activeColumnIndex].entries
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Selected item preview")
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        documentContainer.translatesAutoresizingMaskIntoConstraints = true
        scrollView.documentView = documentContainer
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        previewPane.onOpen = { [weak self] in self?.onOpen?() }
        previewPane.onQuickLook = { [weak self] in self?.onQuickLook?() }
        previewPane.onProperties = { [weak self] in self?.onProperties?() }
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        for pane in columnViews { pane.refreshAppearance(cutURLs: cutURLs, showsExtensions: showsExtensions) }
        previewPane.needsDisplay = true
    }

    override func layout() {
        super.layout()
        layoutColumns()
    }

    func update(rootDirectory: URL?, entries: [FileEntry], selected: Set<URL>, cut: Set<URL>,
                showsExtensions: Bool, showsHidden: Bool) {
        self.showsExtensions = showsExtensions
        self.showsHidden = showsHidden
        self.cutURLs = cut

        // Preserve existing open child column stack when refreshing the same root directory
        // (e.g. after Cut/Copy, Git badge refresh, or file metadata update).
        if let existingRoot = columnStack.first,
           existingRoot.directoryURL == rootDirectory,
           columnStack.count > 1,
           columnViews.count == columnStack.count {
            let preservedRootSelection = existingRoot.selectedURL.flatMap { url in
                entries.contains(where: { $0.url == url }) ? url : nil
            }
            if let preservedRootSelection {
                columnStack[0].entries = entries
                columnStack[0].selectedURL = preservedRootSelection
                columnViews[0].update(entries: entries, selectedURL: preservedRootSelection, cutURLs: cut, showsExtensions: showsExtensions)
                for idx in 1..<columnViews.count {
                    columnViews[idx].refreshAppearance(cutURLs: cut, showsExtensions: showsExtensions)
                }
                layoutColumns()
                return
            }
        }

        childLoadTask?.cancel()
        childLoadTask = nil
        childLoadToken = UUID()

        let firstSelected = entries.first(where: { selected.contains($0.url) })?.url
        columnStack = [ColumnModel(directoryURL: rootDirectory, entries: entries, selectedURL: firstSelected)]
        activeColumnIndex = 0
        rebuildColumnViews()

        if let firstSelected, let entry = entries.first(where: { $0.url == firstSelected }) {
            if entry.kind == .directory {
                previewPane.update(entry: nil)
                loadChildColumn(for: entry.url, afterColumn: 0)
            } else {
                previewPane.update(entry: entry)
            }
        } else {
            previewPane.update(entry: nil)
        }
        layoutColumns()
    }

    func refreshBadgesAndAppearance(cut: Set<URL>, showsExtensions: Bool) {
        self.cutURLs = cut
        self.showsExtensions = showsExtensions
        for pane in columnViews {
            pane.refreshAppearance(cutURLs: cut, showsExtensions: showsExtensions)
        }
    }

    func selectAll() {
        guard columnViews.indices.contains(activeColumnIndex) else { return }
        columnViews[activeColumnIndex].selectAll()
    }

    func setSelection(_ urls: Set<URL>) {
        guard columnViews.indices.contains(activeColumnIndex) else { return }
        columnViews[activeColumnIndex].select(urls: urls)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            childLoadTask?.cancel()
            childLoadTask = nil
        }
    }

    isolated deinit {
        childLoadTask?.cancel()
    }

    func reveal(_ url: URL) {
        guard columnViews.indices.contains(activeColumnIndex) else { return }
        columnViews[activeColumnIndex].reveal(url: url)
    }

    func inlineFilenameAnchor(for url: URL) -> (view: NSView, rect: NSRect, label: NSTextField)? {
        guard columnViews.indices.contains(activeColumnIndex) else { return nil }
        return columnViews[activeColumnIndex].inlineFilenameAnchor(for: url)
    }

    func clear() {
        childLoadTask?.cancel()
        childLoadTask = nil
        columnStack = []
        for pane in columnViews { pane.removeFromSuperview() }
        columnViews = []
        previewPane.update(entry: nil)
        previewPane.removeFromSuperview()
    }

    private func width(forColumn idx: Int) -> CGFloat {
        columnWidths[idx] ?? Self.defaultColumnWidth
    }

    private func rebuildColumnViews() {
        for pane in columnViews { pane.removeFromSuperview() }
        columnViews.removeAll()
        previewPane.removeFromSuperview()

        for (idx, model) in columnStack.enumerated() {
            let pane = makeColumnView(index: idx, model: model)
            pane.tableView.setAccessibilityLabel("Column \(idx + 1): \(model.directoryURL?.lastPathComponent ?? "Folder")")
            documentContainer.addSubview(pane)
            columnViews.append(pane)
        }
        documentContainer.addSubview(previewPane)
        layoutColumns()
    }

    private func makeColumnView(index: Int, model: ColumnModel) -> MillerColumnPaneView {
        let pane = MillerColumnPaneView(columnIndex: index)
        pane.tintsTaggedFolders = tintsTaggedFolders
        pane.gitBadgeForEntry = { [weak self] entry in self?.gitBadgeForEntry?(entry) }
        pane.update(entries: model.entries, selectedURL: model.selectedURL, cutURLs: cutURLs, showsExtensions: showsExtensions)
        pane.onSelectionChange = { [weak self] colIdx, entry in
            self?.handleSelectionChange(inColumn: colIdx, entry: entry)
        }
        pane.onDoubleClick = { [weak self] _, entry in
            guard let self else { return }
            if entry.kind == .directory {
                self.onNavigateToDirectory?(entry.url)
            } else {
                self.onOpen?()
            }
        }
        pane.onResizeDelta = { [weak self] colIdx, delta in
            guard let self else { return }
            let current = self.width(forColumn: colIdx)
            let clamped = min(Self.maxColumnWidth, max(Self.minColumnWidth, current + delta))
            self.columnWidths[colIdx] = clamped
            self.layoutColumns()
        }
        pane.onStepLeft = { [weak self] colIdx in self?.stepLeft(from: colIdx) }
        pane.onStepRight = { [weak self] colIdx in self?.stepRight(from: colIdx) }
        pane.onOpen = { [weak self] in self?.onOpen?() }
        pane.onQuickLook = { [weak self] in self?.onQuickLook?() }
        pane.onProperties = { [weak self] in self?.onProperties?() }
        pane.onTrash = { [weak self] in self?.onTrash?() }
        pane.onRename = { [weak self] in self?.onRename?() }
        pane.tableView.onCopy = { [weak self] in self?.onCopy?() }
        pane.tableView.onCut = { [weak self] in self?.onCut?() }
        pane.tableView.onPaste = { [weak self] in self?.onPaste?() }
        pane.tableView.onUndo = { [weak self] in self?.onUndo?() }
        pane.tableView.commandValidation = { [weak self] sel in self?.commandValidation?(sel) ?? true }
        pane.onContextMenu = { [weak self] in self?.onContextMenu?() }
        pane.onShortcut = { [weak self] in self?.onShortcut?($0) ?? false }
        return pane
    }

    private func handleSelectionChange(inColumn colIdx: Int, entry: FileEntry?) {
        guard columnStack.indices.contains(colIdx) else { return }
        activeColumnIndex = colIdx
        columnStack[colIdx].selectedURL = entry?.url

        if columnStack.count > colIdx + 1 {
            columnStack.removeSubrange((colIdx + 1)...)
            while columnViews.count > columnStack.count {
                columnViews.removeLast().removeFromSuperview()
            }
        }
        childLoadTask?.cancel()
        childLoadTask = nil
        childLoadToken = UUID()

        if let entry {
            if entry.kind == .directory {
                previewPane.update(entry: nil)
                loadChildColumn(for: entry.url, afterColumn: colIdx)
            } else {
                previewPane.update(entry: entry)
            }
        } else {
            previewPane.update(entry: nil)
        }
        layoutColumns()
        onSelectionChange?()
    }

    private func loadChildColumn(for folderURL: URL, afterColumn colIdx: Int) {
        let token = UUID()
        childLoadToken = token
        let includeHidden = showsHidden
        let injectedLoader = childDirectoryLoader
        childLoadTask = Task { [weak self] in
            let loaded: [FileEntry]
            if let injectedLoader, let entries = await injectedLoader(folderURL) {
                loaded = entries
            } else {
                loaded = await Task.detached(priority: .userInitiated) {
                    let keys: [URLResourceKey] = [
                        .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey,
                        .localizedTypeDescriptionKey, .isHiddenKey, .isUbiquitousItemKey, .tagNamesKey
                    ]
                    var options: FileManager.DirectoryEnumerationOptions = []
                    if !includeHidden { options.insert(.skipsHiddenFiles) }
                    guard let urls = try? FileManager.default.contentsOfDirectory(
                        at: folderURL, includingPropertiesForKeys: keys, options: options
                    ) else { return [] }
                    var entries: [FileEntry] = []
                    entries.reserveCapacity(urls.count)
                    for url in urls.prefix(2000) {
                        if Task.isCancelled { return [] }
                        let values = try? url.resourceValues(forKeys: Set(keys))
                        let isDir = values?.isDirectory == true
                        let isLink = values?.isSymbolicLink == true
                        let kind: FileKind = isLink ? .symbolicLink : (isDir ? .directory : .file)
                        let size = isDir ? nil : values?.fileSize.map(Int64.init)
                        let modified = values?.contentModificationDate
                        let tagNames = values?.tagNames ?? []
                        let tagItems: [FinderTagItem] = tagNames.isEmpty
                            ? []
                            : (FinderTagItem.readFromExtendedAttribute(at: url) ?? tagNames.map { FinderTagItem(name: $0) })
                        entries.append(FileEntry(
                            url: url,
                            name: url.lastPathComponent,
                            kind: kind,
                            byteCount: size,
                            modifiedAt: modified,
                            finderTags: tagNames,
                            finderTagItems: tagItems
                        ))
                    }
                    entries.sort { a, b in
                        if (a.kind == .directory) != (b.kind == .directory) {
                            return a.kind == .directory
                        }
                        return a.name.localizedStandardCompare(b.name) == .orderedAscending
                    }
                    return entries
                }.value
            }

            guard !Task.isCancelled, let self, self.childLoadToken == token,
                  self.columnStack.count == colIdx + 1 else { return }
            let childModel = ColumnModel(directoryURL: folderURL, entries: loaded, selectedURL: nil)
            self.columnStack.append(childModel)
            let pane = self.makeColumnView(index: colIdx + 1, model: childModel)
            pane.tableView.setAccessibilityLabel("Column \(colIdx + 2): \(folderURL.lastPathComponent)")
            self.documentContainer.addSubview(pane)
            self.columnViews.append(pane)
            self.layoutColumns()
            self.scrollRightmostVisible()
        }
    }

    private func stepLeft(from colIdx: Int) {
        guard colIdx > 0, columnViews.indices.contains(colIdx - 1) else { return }
        activeColumnIndex = colIdx - 1
        window?.makeFirstResponder(columnViews[activeColumnIndex].tableView)
        onSelectionChange?()
    }

    private func stepRight(from colIdx: Int) {
        if columnViews.indices.contains(colIdx + 1) {
            activeColumnIndex = colIdx + 1
            let target = columnViews[activeColumnIndex]
            if target.tableView.selectedRow < 0, target.tableView.numberOfRows > 0 {
                target.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            }
            window?.makeFirstResponder(target.tableView)
            scrollRightmostVisible()
            onSelectionChange?()
        }
    }

    private func layoutColumns() {
        let height = max(120, scrollView.contentSize.height)
        var x: CGFloat = 0
        for (idx, pane) in columnViews.enumerated() {
            let w = width(forColumn: idx)
            pane.frame = NSRect(x: x, y: 0, width: w, height: height)
            x += w
        }
        let showPreview = previewPane.hasEntry
        previewPane.isHidden = !showPreview
        if showPreview {
            previewPane.frame = NSRect(x: x, y: 0, width: Self.previewColumnWidth, height: height)
            x += Self.previewColumnWidth
        }
        let totalWidth = max(scrollView.contentSize.width, x)
        documentContainer.frame = NSRect(x: 0, y: 0, width: totalWidth, height: height)
    }

    private func scrollRightmostVisible() {
        let maxX = max(0, documentContainer.frame.width - scrollView.contentSize.width)
        scrollView.contentView.scroll(to: NSPoint(x: maxX, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }
}

// MARK: - Column Resize Handle

@MainActor
private final class MillerColumnResizeHandle: NSView {
    var onDragDelta: ((CGFloat) -> Void)?
    private var lastWindowX: CGFloat = 0

    override func resetCursorRects() {
        setAccessibilityElement(false)
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func mouseDown(with event: NSEvent) {
        lastWindowX = event.locationInWindow.x
    }

    override func mouseDragged(with event: NSEvent) {
        let currentX = event.locationInWindow.x
        let delta = currentX - lastWindowX
        lastWindowX = currentX
        if delta != 0 {
            onDragDelta?(delta)
        }
    }
}

// MARK: - Single Miller Column Table Pane

@MainActor
private final class MillerColumnPaneView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    let columnIndex: Int
    let scrollView = NSScrollView()
    let tableView = MillerColumnTableView()
    private let separator = NSBox()
    private let resizeHandle = MillerColumnResizeHandle()
    private var entries: [FileEntry] = []
    private var cutURLs: Set<URL> = []
    private var showsExtensions = true
    var tintsTaggedFolders = true {
        didSet {
            guard oldValue != tintsTaggedFolders else { return }
            tableView.reloadData()
        }
    }
    private var suppressSelection = false

    var gitBadgeForEntry: ((FileEntry) -> GitStatusBadge?)?
    var onSelectionChange: ((Int, FileEntry?) -> Void)?
    var onDoubleClick: ((Int, FileEntry) -> Void)?
    var onResizeDelta: ((Int, CGFloat) -> Void)?
    var onStepLeft: ((Int) -> Void)?
    var onStepRight: ((Int) -> Void)?
    var onOpen: (() -> Void)?
    var onQuickLook: (() -> Void)?
    var onProperties: (() -> Void)?
    var onTrash: (() -> Void)?
    var onRename: (() -> Void)?
    var onContextMenu: (() -> NSMenu?)?
    var onShortcut: ((NSEvent) -> Bool)?

    var selectedURLs: [URL] {
        tableView.selectedRowIndexes.compactMap { entries.indices.contains($0) ? entries[$0].url : nil }
    }

    init(columnIndex: Int) {
        self.columnIndex = columnIndex
        super.init(frame: .zero)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("millerName"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 24
        tableView.intercellSpacing = NSSize(width: 4, height: 1)
        tableView.style = .inset
        tableView.backgroundColor = .clear
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(handleDoubleClick)
        tableView.onLeftArrow = { [weak self] in guard let self else { return }; self.onStepLeft?(self.columnIndex) }
        tableView.onRightArrow = { [weak self] in guard let self else { return }; self.onStepRight?(self.columnIndex) }
        tableView.onOpen = { [weak self] in self?.onOpen?() }
        tableView.onQuickLook = { [weak self] in self?.onQuickLook?() }
        tableView.onProperties = { [weak self] in self?.onProperties?() }
        tableView.onTrash = { [weak self] in self?.onTrash?() }
        tableView.onRename = { [weak self] in self?.onRename?() }
        tableView.onContextMenu = { [weak self] in self?.onContextMenu?() }
        tableView.onShortcut = { [weak self] in self?.onShortcut?($0) ?? false }

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        resizeHandle.translatesAutoresizingMaskIntoConstraints = false
        resizeHandle.onDragDelta = { [weak self] delta in
            guard let self else { return }
            self.onResizeDelta?(self.columnIndex, delta)
        }

        addSubview(scrollView)
        addSubview(separator)
        addSubview(resizeHandle)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: separator.leadingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.topAnchor.constraint(equalTo: topAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
            separator.widthAnchor.constraint(equalToConstant: 1),
            resizeHandle.trailingAnchor.constraint(equalTo: trailingAnchor),
            resizeHandle.topAnchor.constraint(equalTo: topAnchor),
            resizeHandle.bottomAnchor.constraint(equalTo: bottomAnchor),
            resizeHandle.widthAnchor.constraint(equalToConstant: 6)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(entries: [FileEntry], selectedURL: URL?, cutURLs: Set<URL>, showsExtensions: Bool) {
        self.entries = entries
        self.cutURLs = cutURLs
        self.showsExtensions = showsExtensions
        suppressSelection = true
        tableView.reloadData()
        if let selectedURL, let row = entries.firstIndex(where: { $0.url == selectedURL }) {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else {
            tableView.deselectAll(nil)
        }
        suppressSelection = false
    }

    func refreshAppearance(cutURLs: Set<URL>, showsExtensions: Bool) {
        self.cutURLs = cutURLs
        self.showsExtensions = showsExtensions
        let currentSelection = tableView.selectedRowIndexes
        suppressSelection = true
        tableView.reloadData()
        tableView.selectRowIndexes(currentSelection, byExtendingSelection: false)
        suppressSelection = false
    }

    func selectAll() {
        guard !entries.isEmpty else { return }
        tableView.selectAll(nil)
    }

    func select(urls: Set<URL>) {
        suppressSelection = true
        let rows = IndexSet(entries.enumerated().compactMap { urls.contains($0.element.url) ? $0.offset : nil })
        tableView.selectRowIndexes(rows, byExtendingSelection: false)
        suppressSelection = false
    }

    func reveal(url: URL) {
        if let row = entries.firstIndex(where: { $0.url == url }) {
            tableView.scrollRowToVisible(row)
        }
    }

    func inlineFilenameAnchor(for url: URL) -> (view: NSView, rect: NSRect, label: NSTextField)? {
        guard let row = entries.firstIndex(where: { $0.url == url }) else { return nil }
        tableView.scrollRowToVisible(row)
        tableView.layoutSubtreeIfNeeded()
        guard let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView,
              let label = cell.textField else { return nil }
        let rect = tableView.convert(label.bounds, from: label).intersection(tableView.visibleRect)
        return rect.width >= 24 && !rect.isEmpty ? (tableView, rect, label) : nil
    }

    @objc private func handleDoubleClick() {
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
        guard entries.indices.contains(row) else { return }
        onDoubleClick?(columnIndex, entries[row])
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    private static var smallIconCache: [String: NSImage] = [:]

    private static func cachedSmallIcon(for entry: FileEntry) -> NSImage {
        let key: String
        if entry.kind == .directory {
            key = "__dir__"
        } else {
            let ext = entry.url.pathExtension.lowercased()
            key = ext.isEmpty ? "__file__" : "ext:\(ext)"
        }
        if let cached = smallIconCache[key] { return cached }
        let icon: NSImage
        if entry.kind == .directory {
            icon = NSWorkspace.shared.icon(for: .folder)
        } else {
            let ext = entry.url.pathExtension.lowercased()
            if !ext.isEmpty, let ut = UTType(filenameExtension: ext) {
                icon = NSWorkspace.shared.icon(for: ut)
            } else {
                icon = NSWorkspace.shared.icon(for: .data)
            }
        }
        icon.size = NSSize(width: 16, height: 16)
        if smallIconCache.count >= 256 { smallIconCache.removeAll(keepingCapacity: true) }
        smallIconCache[key] = icon
        return icon
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        let entry = entries[row]
        let id = NSUserInterfaceItemIdentifier("millerCell")
        let cell: MillerColumnCellView
        if let reused = tableView.makeView(withIdentifier: id, owner: self) as? MillerColumnCellView {
            cell = reused
        } else {
            cell = MillerColumnCellView()
            cell.identifier = id
        }
        let icon = Self.cachedSmallIcon(for: entry)
        let rawDisplayName = showsExtensions || entry.kind == .directory ? entry.name : (entry.name as NSString).deletingPathExtension
        let displayName = (rawDisplayName.isEmpty ? entry.name : rawDisplayName).singleLineDisplayName
        let isCut = cutURLs.contains(entry.url)
        let isHiddenFile = entry.name.hasPrefix(".")
        let badge = gitBadgeForEntry?(entry)
        cell.configure(
            icon: icon,
            title: displayName,
            isFolder: entry.kind == .directory,
            alpha: isCut ? 0.45 : (isHiddenFile ? 0.58 : 1.0),
            gitBadge: badge,
            tagItems: entry.finderTagItems,
            tintTaggedFolders: tintsTaggedFolders
        )
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !suppressSelection else { return }
        let row = tableView.selectedRow
        let entry = entries.indices.contains(row) ? entries[row] : nil
        onSelectionChange?(columnIndex, entry)
    }
}

@MainActor
private final class MillerColumnTableView: NSTableView, NSMenuItemValidation {
    var onLeftArrow: (() -> Void)?
    var onRightArrow: (() -> Void)?
    var onOpen: (() -> Void)?
    var onQuickLook: (() -> Void)?
    var onProperties: (() -> Void)?
    var onTrash: (() -> Void)?
    var onRename: (() -> Void)?
    var onCopy: (() -> Void)?
    var onCut: (() -> Void)?
    var onPaste: (() -> Void)?
    var onUndo: (() -> Void)?
    var commandValidation: ((Selector?) -> Bool)?
    var onContextMenu: (() -> NSMenu?)?
    var onShortcut: ((NSEvent) -> Bool)?

    @objc func copy(_ sender: Any?) { if commandValidation?(#selector(copy(_:))) != false { onCopy?() } }
    @objc func cut(_ sender: Any?) { if commandValidation?(#selector(cut(_:))) != false { onCut?() } }
    @objc func paste(_ sender: Any?) { if commandValidation?(#selector(paste(_:))) != false { onPaste?() } }
    @objc func undo(_ sender: Any?) { if commandValidation?(#selector(undo(_:))) != false { onUndo?() } }
    func validateMenuItem(_ item: NSMenuItem) -> Bool { commandValidation?(item.action) ?? true }

    override func keyDown(with event: NSEvent) {
        if onShortcut?(event) == true { return }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags.isEmpty {
            switch event.keyCode {
            case 123: onLeftArrow?(); return
            case 124: onRightArrow?(); return
            case 36, 76: onOpen?(); return
            case 49: onQuickLook?(); return
            default: break
            }
        } else if flags == .command {
            if event.keyCode == 51 { onTrash?(); return }
            if event.charactersIgnoringModifiers?.lowercased() == "i" { onProperties?(); return }
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0, !selectedRowIndexes.contains(row) {
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        return onContextMenu?()
    }
}

@MainActor
private final class MillerColumnCellView: NSTableCellView {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let tagDots = FinderTagDotsView()
    private let gitBadgeLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyDown

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.usesSingleLineMode = true
        titleLabel.maximumNumberOfLines = 1
        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.textField = titleLabel

        tagDots.translatesAutoresizingMaskIntoConstraints = false
        tagDots.setContentHuggingPriority(.required, for: .horizontal)
        tagDots.setContentCompressionResistancePriority(.required, for: .horizontal)

        gitBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        gitBadgeLabel.font = .monospacedSystemFont(ofSize: 10, weight: .semibold)
        gitBadgeLabel.alignment = .center
        gitBadgeLabel.isHidden = true
        gitBadgeLabel.setContentHuggingPriority(.required, for: .horizontal)

        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronView.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        chevronView.contentTintColor = .tertiaryLabelColor

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(tagDots)
        addSubview(gitBadgeLabel)
        addSubview(chevronView)
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: tagDots.leadingAnchor, constant: -4),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            tagDots.trailingAnchor.constraint(equalTo: gitBadgeLabel.leadingAnchor, constant: -4),
            tagDots.centerYAnchor.constraint(equalTo: centerYAnchor),
            gitBadgeLabel.trailingAnchor.constraint(equalTo: chevronView.leadingAnchor, constant: -4),
            gitBadgeLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevronView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevronView.widthAnchor.constraint(equalToConstant: 10)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(icon: NSImage, title: String, isFolder: Bool, alpha: CGFloat, gitBadge: GitStatusBadge?, tagItems: [FinderTagItem] = [], tintTaggedFolders: Bool = false) {
        if isFolder, tintTaggedFolders, let primary = tagItems.first(where: { $0.colorIndex > 0 }),
           let tintedFolder = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil) {
            tintedFolder.isTemplate = true
            iconView.image = tintedFolder
            iconView.contentTintColor = FinderTagPalette.color(for: primary)
        } else {
            iconView.image = icon
            iconView.contentTintColor = nil
        }
        titleLabel.stringValue = title
        chevronView.isHidden = !isFolder
        alphaValue = alpha
        tagDots.configure(items: tagItems)
        if let gitBadge {
            gitBadgeLabel.stringValue = gitBadge.text
            gitBadgeLabel.textColor = gitBadge.semanticColor
            gitBadgeLabel.toolTip = gitBadge.details.joined(separator: " · ")
            gitBadgeLabel.isHidden = false
        } else {
            gitBadgeLabel.stringValue = ""
            gitBadgeLabel.isHidden = true
        }
    }
}

// MARK: - Rightmost Quick Preview & Metadata Column (Off-Main Async + Scrollable)

@MainActor
private final class MillerPreviewColumnView: NSView {
    private let scrollView = NSScrollView()
    private let contentStack = NSStackView()
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(wrappingLabelWithString: "")
    private let kindLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(wrappingLabelWithString: "")
    private let snippetLabel = NSTextField(wrappingLabelWithString: "")
    private let openButton = NSButton(title: "Open", target: nil, action: nil)
    private let quickLookButton = NSButton(title: "Quick Look", target: nil, action: nil)
    private let infoButton = NSButton(title: "Properties", target: nil, action: nil)

    private var previewTask: Task<Void, Never>?
    private var previewToken = UUID()

    var onOpen: (() -> Void)?
    var onQuickLook: (() -> Void)?
    var onProperties: (() -> Void)?
    private(set) var hasEntry = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Selected item preview")
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        nameLabel.alignment = .center
        nameLabel.maximumNumberOfLines = 2
        nameLabel.lineBreakMode = .byTruncatingMiddle

        kindLabel.font = .systemFont(ofSize: 12)
        kindLabel.textColor = .secondaryLabelColor
        kindLabel.alignment = .center

        metaLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.alignment = .left

        snippetLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        snippetLabel.textColor = .secondaryLabelColor
        snippetLabel.alignment = .left
        snippetLabel.isHidden = true

        for button in [openButton, quickLookButton, infoButton] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.target = self
        }
        openButton.action = #selector(triggerOpen)
        quickLookButton.action = #selector(triggerQuickLook)
        infoButton.action = #selector(triggerProperties)

        let actions = NSStackView(views: [openButton, quickLookButton, infoButton])
        actions.orientation = .horizontal
        actions.spacing = 6
        actions.alignment = .centerY

        contentStack.setViews([iconView, nameLabel, kindLabel, actions, metaLabel, snippetLabel], in: .leading)
        contentStack.orientation = .vertical
        contentStack.alignment = .centerX
        contentStack.spacing = 10
        contentStack.edgeInsets = NSEdgeInsets(top: 24, left: 16, bottom: 20, right: 16)
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        let docView = NSView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(contentStack)
        scrollView.documentView = docView
        addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            docView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            contentStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            contentStack.topAnchor.constraint(equalTo: docView.topAnchor),
            contentStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 96),
            iconView.heightAnchor.constraint(equalToConstant: 96),
            metaLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -32),
            snippetLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -32)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(entry: FileEntry?) {
        previewTask?.cancel()
        previewTask = nil
        let token = UUID()
        previewToken = token

        guard let entry else {
            hasEntry = false
            snippetLabel.isHidden = true
            snippetLabel.stringValue = ""
            return
        }
        hasEntry = true
        let baseIcon: NSImage
        if entry.kind == .directory {
            baseIcon = NSWorkspace.shared.icon(for: .folder)
        } else if !entry.url.pathExtension.isEmpty, let ut = UTType(filenameExtension: entry.url.pathExtension.lowercased()) {
            baseIcon = NSWorkspace.shared.icon(for: ut)
        } else {
            baseIcon = NSWorkspace.shared.icon(for: .data)
        }
        baseIcon.size = NSSize(width: 96, height: 96)
        iconView.image = baseIcon
        nameLabel.stringValue = entry.name.singleLineDisplayName
        kindLabel.stringValue = entry.kind == .directory ? "Folder" : "Loading…"
        metaLabel.stringValue = entry.byteCount.map { "Size: \(FileSizeText.string($0))" } ?? ""
        snippetLabel.isHidden = true
        snippetLabel.stringValue = ""

        let url = entry.url
        let entrySize = entry.byteCount
        let entryMod = entry.modifiedAt
        let isDir = entry.kind == .directory

        previewTask = Task { [weak self] in
            let details: (kind: String, meta: String, snippet: String?, thumbnail: NSImage?) = await Task.detached(priority: .utility) {
                guard !Task.isCancelled else { return ("", "", nil, nil) }
                let kindText = (try? url.resourceValues(forKeys: [.localizedTypeDescriptionKey]).localizedTypeDescription)
                    ?? (isDir ? "Folder" : "Document")
                var lines: [String] = []
                if let size = entrySize {
                    lines.append("Size: \(FileSizeText.string(size))")
                }
                if let modified = entryMod {
                    lines.append("Modified: \(modified.formatted(date: .abbreviated, time: .shortened))")
                }
                let tags = LocalMetadataMutation.readFinderTags(at: url)
                if !tags.isEmpty {
                    lines.append("Tags: \(tags.joined(separator: ", "))")
                }
                if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                   let mode = (attrs[.posixPermissions] as? NSNumber)?.uint16Value {
                    lines.append(String(format: "Permissions: %04o", mode & 0o7777))
                }
                var thumb: NSImage?
                var snippet: String?
                let ext = url.pathExtension.lowercased()
                if !isDir, ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"].contains(ext),
                   (entrySize ?? 0) <= 25 * 1024 * 1024,
                   let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
                    let opts: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceThumbnailMaxPixelSize: 256,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true
                    ]
                    if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                        thumb = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    }
                } else if !isDir, (entrySize ?? 0) > 0, (entrySize ?? 0) <= 2 * 1024 * 1024,
                          let handle = try? FileHandle(forReadingFrom: url) {
                    defer { try? handle.close() }
                    if let sample = try? handle.read(upToCount: 8 * 1024), !sample.isEmpty, !sample.contains(0),
                       let text = String(data: sample, encoding: .utf8) {
                        let previewLines = text.components(separatedBy: .newlines).prefix(18).joined(separator: "\n")
                        if !previewLines.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            snippet = previewLines
                        }
                    }
                }
                return (kindText, lines.joined(separator: "\n"), snippet, thumb)
            }.value

            guard !Task.isCancelled, let self, self.previewToken == token else { return }
            self.kindLabel.stringValue = details.kind
            self.metaLabel.stringValue = details.meta
            if let thumb = details.thumbnail {
                self.iconView.image = thumb
            }
            if let snippet = details.snippet {
                self.snippetLabel.stringValue = snippet
                self.snippetLabel.isHidden = false
            } else {
                self.snippetLabel.isHidden = true
            }
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            previewTask?.cancel()
            previewTask = nil
        }
    }

    isolated deinit {
        previewTask?.cancel()
    }

    @objc private func triggerOpen() { onOpen?() }
    @objc private func triggerQuickLook() { onQuickLook?() }
    @objc private func triggerProperties() { onProperties?() }
}
