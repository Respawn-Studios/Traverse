import AppKit
import ExplorerCore

/// Shared presentation for native cloud tabs. The provider controller owns
/// the checked page, selection authority, requests and file operations.
@MainActor final class CloudFileListingView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    struct Row {
        let name: String
        let isFolder: Bool
        let byteCount: Int64?
        let modifiedAt: Date?
        var location: String? = nil
        var kindLabel: String? = nil

        var kind: String { kindLabel ?? FileKindText.string(name: name, kind: isFolder ? "directory" : "file") }
    }

    let table = RemoteFileTableView()
    let scroll = NSScrollView()
    var selectionDidChange: (() -> Void)?
    var allowsFileDrop: ((NSDraggingInfo) -> Bool)?
    var acceptFileDrop: ((NSDraggingInfo) -> Bool)?
    var targetedFileDrop: (validate: (NSDraggingInfo, Int?) -> Bool, accept: (NSDraggingInfo, Int?) -> Bool)?
    var fileDragWriter: ((Int) -> (any NSPasteboardWriting)?)?
    var fileDragBegan: ((NSDraggingSession, IndexSet) -> Void)?
    var fileDragEnded: ((NSDraggingSession) -> Void)?
    private var rows: [Row] = []
    private var visibleSourceIndices: [Int] = []
    private var location: BrowserLocation?
    private var hasLocationColumn = false
    private(set) var hasPage = false
    private(set) var loadedNameQuery = ""
    private(set) var selectionRevision = UUID()

    private var itemCountDescription: String {
        if !loadedNameQuery.isEmpty { return "\(visibleSourceIndices.count.formatted()) of \(rows.count.formatted()) loaded items shown" }
        return rows.count == 1 ? "1 item" : "\(rows.count.formatted()) items"
    }

    var statusDetails: [String] {
        var details = [itemCountDescription]
        if let source = selectedSourceIndex {
            let row = rows[source]
            details.append(row.isFolder ? "1 folder selected" : "1 file selected")
            if !row.isFolder, let bytes = row.byteCount, bytes >= 0 { details.append(FileSizeText.string(bytes)) }
        } else if table.numberOfSelectedRows > 1 {
            details.append("\(table.numberOfSelectedRows.formatted()) selected")
            let selected = table.selectedRowIndexes.lazy.map { index -> Int64? in
                guard let source = self.sourceIndex(for: index), !self.rows[source].isFolder else { return nil }
                return self.rows[source].byteCount
            }
            if let total = FileSizeText.completeTotal(of: selected) { details.append(total) }
        }
        return details
    }

    var selectedSourceIndex: Int? {
        guard table.numberOfSelectedRows == 1 else { return nil }
        return sourceIndex(for: table.selectedRow)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        for (id, title, width, minimum) in [("name", "Name", 300.0, 145.0), ("location", "Folder", 200, 100),
            ("type", "Kind", 100, 70), ("size", "Size", 92, 70), ("modified", "Date Modified", 174, 125)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            column.minWidth = minimum
            column.resizingMask = .userResizingMask
            column.isHidden = id == "location"
            column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: true)
            table.addTableColumn(column)
        }
        table.headerView = FileTableHeaderView(frame: table.headerView?.frame ?? .init(x: 0, y: 0, width: 800, height: 28))
        table.style = .plain
        table.dataSource = self
        table.delegate = self
        table.allowsMultipleSelection = true
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        table.marquee = TableMarqueeSelection(table: table, scroll: scroll, parent: self,
            revision: { [weak table] in table?.marqueeRevision ?? 0 },
            pointerBehavior: { [weak table] in table?.behavior ?? .mac })
        table.marquee?.onBegin = { [weak table] in table?.onFocus?() }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        table.marquee?.layout()
    }

    func show(_ rows: [Row], in location: BrowserLocation, locationTitle: String? = nil, dateTitle: String = "Date Modified") {
        if self.location != location { loadedNameQuery = "" }
        self.location = location
        hasPage = true
        display(rows, locationTitle: locationTitle, dateTitle: dateTitle)
    }

    func clear(whileLoading next: BrowserLocation? = nil) {
        if next == nil || location != next { loadedNameQuery = "" }
        location = next
        hasPage = false
        display([], locationTitle: nil, dateTitle: "Date Modified")
    }

    func filterNames(_ query: String) {
        guard hasPage, !query.utf8.elementsEqual(loadedNameQuery.utf8) else { return }
        let selected = selectedSourceIndices
        loadedNameQuery = query
        reload(preserving: selected)
    }

    func selectSourceIndex(_ source: Int) {
        guard let row = visibleSourceIndices.firstIndex(of: source) else { return }
        table.selectRowIndexes(.init(integer: row), byExtendingSelection: false)
    }

    func selectSourceIndices(_ sources: Set<Int>) {
        let rows = IndexSet(visibleSourceIndices.indices.filter { sources.contains(visibleSourceIndices[$0]) })
        table.selectRowIndexes(rows, byExtendingSelection: false)
    }

    func selectionIsCurrent(in browser: BrowserViewController, matching owner: @escaping @MainActor () -> Bool)
        -> @MainActor () -> Bool {
        let tab = browser.activeID, visit = browser.locationVisitID, revision = selectionRevision
        return { [weak self, weak browser] in
            guard let self, let browser else { return false }
            return !browser.isBrowserSuspended && browser.activeID == tab && browser.locationVisitID == visit
                && selectionRevision == revision && owner()
        }
    }

    private func display(_ rows: [Row], locationTitle: String?, dateTitle: String) {
        self.rows = rows
        hasLocationColumn = locationTitle != nil
        // Changing column visibility can ask the data source for cells synchronously.
        reload(preserving: [])
        let column = table.tableColumn(withIdentifier: .init("location"))
        column?.isHidden = locationTitle == nil
        column?.title = locationTitle ?? "Folder"
        table.tableColumn(withIdentifier: .init("modified"))?.title = dateTitle
    }

    private func reload(preserving selected: Set<Int>) {
        let filtered = loadedNameQuery.isEmpty ? Array(rows.indices) : rows.indices.filter {
            rows[$0].name.range(of: loadedNameQuery, options: .caseInsensitive) != nil
        }
        let order = table.sortDescriptors.first
        visibleSourceIndices = order?.key == "location" && !hasLocationColumn
            ? filtered : Self.sorted(filtered, in: rows, by: order)
        table.reloadData()
        let matching = IndexSet(visibleSourceIndices.indices.filter { selected.contains(visibleSourceIndices[$0]) })
        if matching.isEmpty { table.deselectAll(nil) }
        else { table.selectRowIndexes(matching, byExtendingSelection: false) }
    }

    var selectedSourceIndices: Set<Int> {
        Set(table.selectedRowIndexes.compactMap { sourceIndex(for: $0) })
    }

    static func sorted(_ indices: [Int], in rows: [Row], by order: NSSortDescriptor?) -> [Int] {
        guard let order, let field = order.key else { return indices }
        return indices.sorted { lhs, rhs in
            let left = rows[lhs], right = rows[rhs]
            let comparison: ComparisonResult = switch field {
            case "name": Self.compare(left.name, right.name, ascending: order.ascending) { $0.localizedStandardCompare($1) }
            case "location": Self.compare(left.location, right.location, ascending: order.ascending) { $0.localizedStandardCompare($1) }
            case "type", "kind": Self.compare(left.kind, right.kind, ascending: order.ascending) { $0.localizedStandardCompare($1) }
            case "size": Self.compare(left.byteCount, right.byteCount, ascending: order.ascending, using: Self.order)
            case "modified": Self.compare(left.modifiedAt, right.modifiedAt, ascending: order.ascending, using: Self.order)
            default: .orderedSame
            }
            return comparison == .orderedSame ? lhs < rhs : comparison == .orderedAscending
        }
    }

    private static func compare<Value>(_ left: Value?, _ right: Value?, ascending: Bool,
                                       using comparison: (Value, Value) -> ComparisonResult) -> ComparisonResult {
        switch (left, right) {
        case let (.some(left), .some(right)): ascending ? comparison(left, right) : comparison(right, left)
        case (.some, .none): .orderedAscending
        case (.none, .some): .orderedDescending
        case (.none, .none): .orderedSame
        }
    }

    private static func order<Value: Comparable>(_ left: Value, _ right: Value) -> ComparisonResult {
        if left == right { return .orderedSame }
        return left < right ? .orderedAscending : .orderedDescending
    }

    func sourceIndex(for row: Int) -> Int? {
        guard visibleSourceIndices.indices.contains(row) else { return nil }
        return visibleSourceIndices[row]
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visibleSourceIndices.count }

    func tableViewSelectionDidChange(_ notification: Notification) {
        selectionRevision = UUID()
        selectionDidChange?()
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        let selected = selectedSourceIndices
        selectionRevision = UUID()
        reload(preserving: selected)
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        fileDragWriter?(row)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        fileDragBegan?(session, rowIndexes)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession,
                   endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        fileDragEnded?(session)
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                   proposedDropOperation operation: NSTableView.DropOperation) -> NSDragOperation {
        if let targetedFileDrop {
            let folder = operation == .on ? folderSourceIndex(for: row) : nil
            guard targetedFileDrop.validate(info, folder) else { return [] }
            tableView.setDropRow(folder == nil ? -1 : row, dropOperation: .on)
            return .copy
        }
        guard allowsFileDrop?(info) == true else { return [] }
        tableView.setDropRow(-1, dropOperation: .on)
        return .copy
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
                   dropOperation: NSTableView.DropOperation) -> Bool {
        guard dropOperation == .on else { return false }
        if let targetedFileDrop {
            let folder = folderSourceIndex(for: row)
            guard row == -1 || folder != nil else { return false }
            return targetedFileDrop.accept(info, folder)
        }
        return row == -1 && acceptFileDrop?(info) == true
    }

    private func folderSourceIndex(for row: Int) -> Int? {
        guard let source = sourceIndex(for: row), rows[source].isFolder else { return nil }
        return source
    }

    private static let modifiedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let source = sourceIndex(for: row) else { return nil }
        let item = rows[source]
        let key = tableColumn?.identifier.rawValue ?? "name"
        let value: String = switch key {
        case "type": item.kind
        case "size": item.byteCount.map(FileSizeText.string) ?? "–"
        case "modified": item.modifiedAt.map(Self.modifiedFormatter.string(from:)) ?? "–"
        case "location": item.location ?? "–"
        default: item.name
        }
        let role = key == "name" ? FileIconRole.classify(name: item.name, kind: item.isFolder ? "directory" : "file") : nil
        return FileTableCell.remote(in: tableView, column: key, text: value, role: role)
    }
}
