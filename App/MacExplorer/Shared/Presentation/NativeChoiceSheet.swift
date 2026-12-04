import AppKit
import SwiftUI

@MainActor private final class NativeChoiceWindow: NSWindow {
    var moveChoiceFocus: ((Bool) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 48,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           moveChoiceFocus?(event.modifierFlags.contains(.shift)) == true { return }
        super.sendEvent(event)
    }
}

/// The parent owns the choice. Cancelling its work ends the exact sheet and
/// returns without delivering a selection.
@MainActor final class NativeChoiceSheet<Value: Sendable> {
    struct Row {
        let title: String
        let detail: String
        let value: Value
        var isEnabled = true
        var help: String?
        var confirmationTitle: String?
        var additionalTitle: String?
        var icon: NSImage?
        var section: String?
        var searchTerms: [String] = []
    }

    struct Button {
        let title: String
        var identifier: String?
        var isEnabled = true
        var admits: ((Value) -> Bool)?
        var fixedValue: Value?
        let resolve: (Value, Bool) -> Value

        func canChoose(_ value: Value) -> Bool { isEnabled && admits?(value) != false }

        func choice(for selection: Value?) -> Value? {
            guard let value = fixedValue ?? selection, canChoose(value) else { return nil }
            return value
        }
    }

    struct Option {
        let title: String
        let help: String
        let initial: Bool
    }

    struct SelectionPreview {
        let height: CGFloat
        let makeView: (Value) -> NSView
    }

    struct SectionFilter {
        let allTitle: String
        let accessibilityLabel: String
        var initialSection: String? = nil
    }

    private let window: NativeChoiceWindow
    private var value: Value?

    private init(title: String, size: NSSize) {
        window = NativeChoiceWindow(contentRect: .init(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
    }

    convenience init<Content: View>(title: String, content: (@escaping (Value?) -> Void) -> Content) {
        let size = NSSize(width: 418, height: 451)
        self.init(title: title, size: size)
        window.contentViewController = InterfaceHostingController(rootView: content { [weak self] in self?.finish($0) })
        // Installing the host can reset the frame because its automatic sizing is off.
        window.contentMinSize = size
        window.setContentSize(size)
    }

    convenience init(title: String, heading: String, confirm: String, rows: [Row], initialSelection: Int = 0,
                     preview: SelectionPreview? = nil, size: NSSize? = nil, note: String? = nil, filterPrompt: String? = nil) {
        let fitsShortList = size == nil && preview == nil && filterPrompt == nil && (1...2).contains(rows.count)
            && rows.allSatisfy { $0.section == nil }
        self.init(title: title, heading: heading, rows: rows, primary: .init(title: confirm) { value, _ in value },
                  note: note, initialSelection: initialSelection, preview: preview, filterPrompt: filterPrompt,
                  size: size ?? .init(width: 480, height: note == nil ? 245 : 285), fitsShortList: fitsShortList)
    }

    convenience init(title: String, heading: String, rows: [Row], primary: Button, alternate: Button? = nil, additional: Button? = nil,
                     option: Option? = nil, note: String? = nil, selectionAction: Button? = nil, initialSelection: Int = 0,
                     preview: SelectionPreview? = nil, filterPrompt: String? = nil, initialFilter: String = "",
                     sectionFilter: SectionFilter? = nil, size: NSSize, fitsShortList: Bool = false) {
        self.init(title: title, size: size)
        let list = NativeChoiceList(heading: heading, rows: rows, primary: primary, alternate: alternate, additional: additional,
            option: option, note: note, selectionAction: selectionAction, initialSelection: initialSelection, preview: preview,
            filterPrompt: filterPrompt, initialFilter: initialFilter, sectionFilter: sectionFilter, fitsShortList: fitsShortList) {
                [weak self] in self?.finish($0)
            }
        var contentSize = size
        if fitsShortList {
            let width = list.view.widthAnchor.constraint(equalToConstant: size.width)
            width.isActive = true
            let height = ceil(list.view.fittingSize.height)
            width.isActive = false
            if height > 0 { contentSize.height = height }
        }
        window.contentViewController = list
        window.contentMinSize = contentSize
        window.setContentSize(contentSize)
        window.initialFirstResponder = list.firstFocusView
        window.moveChoiceFocus = { [weak list, weak window] backwards in
            guard let list, let window else { return false }
            return list.moveFocus(in: window, backwards: backwards)
        }
    }

    func choose(in parent: NSWindow, allowingControlledVerification: Bool = false) async -> Value? {
        #if DEBUG
        let canPresent = parent.isKeyWindow || allowingControlledVerification
        #else
        let canPresent = parent.isKeyWindow
        #endif
        guard !Task.isCancelled, canPresent, parent.attachedSheet == nil, window.sheetParent == nil,
              let content = window.contentView, !window.frame.isEmpty, !content.bounds.isEmpty else { return nil }
        let chosen: Value? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                parent.beginSheet(window) { [self] response in
                    window.orderOut(nil)
                    let chosen = response == .OK ? value : nil
                    value = nil
                    continuation.resume(returning: chosen)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(nil) }
        }
        return Task.isCancelled ? nil : chosen
    }

    var isReturningKeyFocus: Bool {
        NSApp.keyWindow === window && !window.isVisible && window.sheetParent == nil
    }

    var currentFilter: String { (window.contentViewController as? NativeChoiceList<Value>)?.filterText ?? "" }
    var currentSection: String? { (window.contentViewController as? NativeChoiceList<Value>)?.selectedSection }
    var currentSelection: Value? { (window.contentViewController as? NativeChoiceList<Value>)?.selectedValue }

    #if DEBUG
    var contentForVerification: NSView? { window.contentView }
    func captureForVerification(to url: URL, appearance: NSAppearance.Name? = nil) async throws {
        let previous = window.appearance
        if let appearance { window.appearance = NSAppearance(named: appearance) }
        defer { window.appearance = previous }
        try await UIVerification.snapshot(window, to: url)
    }
    #endif

    private func finish(_ choice: Value?) {
        guard let parent = window.sheetParent else { return }
        value = choice
        parent.endSheet(window, returnCode: choice == nil ? .cancel : .OK)
    }
}

@MainActor private final class NativeChoiceList<Value: Sendable>: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private final class ChoiceTable: NSTableView {
        var choose: (() -> Void)?
        var cancel: (() -> Void)?

        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 36, 76: choose?()
            case 53: cancel?()
            default: super.keyDown(with: event)
            }
        }
    }

    private final class SectionMenu: NSPopUpButton {
        override var acceptsFirstResponder: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    }

    typealias Row = NativeChoiceSheet<Value>.Row
    typealias Button = NativeChoiceSheet<Value>.Button
    typealias Option = NativeChoiceSheet<Value>.Option
    typealias Preview = NativeChoiceSheet<Value>.SelectionPreview
    typealias SectionFilter = NativeChoiceSheet<Value>.SectionFilter
    let table: NSTableView
    private let rows: [Row]
    private enum DisplayedRow: Equatable { case section(String), choice(Int) }
    private let hasSections: Bool
    private var displayedRows: [DisplayedRow]?
    private(set) var filterText = ""
    private var filterField: NSSearchField?
    private let sectionNames: [String]
    private var sectionMenu: NSPopUpButton?
    private(set) var selectedSection: String?
    private var emptySearchLabel: NSTextField?
    private var queryInput: NativeQueryInput?
    var firstFocusView: NSView { filterField ?? table }
    private let finish: (Value?) -> Void
    private let primary: Button
    private let alternate: Button?
    private let additional: Button?
    private let selectionAction: Button?
    private let selectionActionButton = BrowserKeyboardButton(frame: .zero)
    private let confirmButton = BrowserKeyboardButton(frame: .zero)
    private let alternateButton = BrowserKeyboardButton(frame: .zero)
    private let additionalButton = BrowserKeyboardButton(frame: .zero)
    private let cancelButton = BrowserKeyboardButton(frame: .zero)
    private var optionButton: BrowserKeyboardButton?
    private let preview: Preview?
    private let previewHost: NSView?
    private var previewedRow: Int?

    init(heading: String, rows: [Row], primary: Button, alternate: Button?, additional: Button?, option: Option?, note: String?,
         selectionAction: Button?, initialSelection: Int,
         preview: Preview?, filterPrompt: String?, initialFilter: String, sectionFilter: SectionFilter?, fitsShortList: Bool,
         finish: @escaping (Value?) -> Void) {
        let choices = ChoiceTable()
        table = choices
        self.rows = rows
        hasSections = rows.contains { $0.section != nil }
        var seen = Set<String>()
        sectionNames = sectionFilter == nil ? [] : rows.compactMap(\.section).filter { seen.insert($0).inserted }
        self.finish = finish
        self.primary = primary
        self.alternate = alternate
        self.additional = additional
        self.selectionAction = selectionAction
        self.preview = preview
        previewHost = preview.map { _ in NSView() }
        super.init(nibName: nil, bundle: nil)
        view = NSView()
        let column = NSTableColumn(identifier: .init("choice"))
        column.width = 450
        column.resizingMask = .autoresizingMask
        choices.addTableColumn(column)
        choices.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        choices.autoresizingMask = [.width]
        choices.style = .plain
        choices.headerView = nil
        choices.allowsColumnReordering = false
        choices.allowsColumnResizing = false
        if sectionFilter != nil {
            // Filterable headings should scroll with their rows so a restored
            // selection can sit at the top without being covered by its heading.
            choices.floatsGroupRows = false
        }
        choices.allowsEmptySelection = !rows.contains(where: \.isEnabled)
        choices.setAccessibilityLabel(heading)
        let rowHeight: CGFloat = 36
        InterfaceMetrics.setRowHeight(choices, base: rowHeight)
        choices.dataSource = self
        choices.delegate = self
        choices.target = self
        choices.doubleAction = #selector(activateClickedRow(_:))
        choices.choose = { [weak self] in self?.accept(nil) }
        choices.cancel = { [weak self] in self?.cancel(nil) }

        let scroll = CommandDiscoveryPresentation.ResultsScrollView()
        scroll.documentView = choices
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        if fitsShortList {
            let height = CGFloat(rows.count) * (rowHeight + choices.intercellSpacing.height)
            scroll.heightAnchor.constraint(equalToConstant: height).interfaceScaled.isActive = true
        } else {
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 108).interfaceScaled.isActive = true
        }
        cancelButton.title = "Cancel"
        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.bezelStyle = .rounded
        InterfaceMetrics.setFont(cancelButton, base: .systemFont(ofSize: 12))
        configure(confirmButton, for: primary, selector: #selector(accept(_:)))
        confirmButton.keyEquivalent = "\r"
        var footerViews: [NSView] = [NSView(), cancelButton]
        if let additional {
            configure(additionalButton, for: additional, selector: #selector(acceptAdditional(_:)))
            footerViews.append(additionalButton)
        }
        if let alternate {
            configure(alternateButton, for: alternate, selector: #selector(acceptAlternate(_:)))
            footerViews.append(alternateButton)
        }
        footerViews.append(confirmButton)
        let footer = NSStackView(views: footerViews)
        let title = label(heading, size: 12, color: .secondaryLabelColor)
        title.lineBreakMode = .byTruncatingMiddle
        var contents: [NSView] = [title]
        if let filterPrompt {
            let field = makeFilter(placeholder: filterPrompt)
            filterText = Self.normalizedFilter(initialFilter)
            field.stringValue = filterText
            if let sectionFilter, sectionNames.count > 1 {
                let picker = makeSectionMenu(sectionFilter)
                let filters = NSStackView(views: [field, picker])
                filters.alignment = .centerY
                filters.spacing = 8
                contents.append(filters)
            } else { contents.append(field) }
        }
        contents.append(scroll)
        if let previewHost, let preview {
            previewHost.clipsToBounds = true
            previewHost.heightAnchor.constraint(equalToConstant: preview.height).interfaceScaled.isActive = true
            contents.append(previewHost)
        }
        if let option {
            let check = BrowserKeyboardButton(checkboxWithTitle: option.title, target: nil, action: nil)
            check.state = option.initial ? .on : .off
            check.toolTip = option.help
            InterfaceMetrics.setFont(check, base: .systemFont(ofSize: 12))
            optionButton = check
            contents.append(check)
        }
        if let note {
            let detail = label(note, size: 11, color: .secondaryLabelColor)
            detail.lineBreakMode = .byWordWrapping
            detail.maximumNumberOfLines = 3
            contents.append(detail)
        }
        if let selectionAction {
            configure(selectionActionButton, for: selectionAction, selector: #selector(acceptSelectionAction(_:)))
            contents.append(NSStackView(views: [selectionActionButton, NSView()]))
        }
        contents.append(footer)
        let stack = NSStackView(views: contents)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = .init(top: 12, left: 14, bottom: 12, right: 14)
        pin(stack, inside: view)
        for child in contents {
            child.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true
        }
        if filterPrompt != nil {
            let empty = label("No matches", size: 12, color: .secondaryLabelColor)
            empty.setAccessibilityIdentifier("choice-filter-no-results")
            empty.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(empty)
            NSLayoutConstraint.activate([empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
                                         empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor)])
            emptySearchLabel = empty
        }
        updateRows(matching: filterText.split(whereSeparator: \.isWhitespace).map(String.init))
        choices.reloadData()
        let selection = rows.indices.contains(initialSelection) && rows[initialSelection].isEnabled
            ? initialSelection : rows.firstIndex(where: \.isEnabled)
        if let first = selection.flatMap(displayedIndex(for:)) ?? (0..<visibleCount).first(where: { tableView(table, shouldSelectRow: $0) }) {
            choices.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false)
            choices.scrollRowToVisible(first)
        }
        updateSelection()
    }

    required init?(coder: NSCoder) { nil }

    func moveFocus(in window: NSWindow, backwards: Bool) -> Bool {
        // An interactive preview retains the window's native key-view loop.
        guard previewHost == nil else { return false }
        let candidates: [NSView?] = [filterField, sectionMenu, table, optionButton,
            selectionAction == nil ? nil : selectionActionButton, cancelButton, additional == nil ? nil : additionalButton,
            alternate == nil ? nil : alternateButton, confirmButton]
        let controls = candidates.compactMap { $0 }.filter(\.acceptsFirstResponder)
        guard !controls.isEmpty else { return false }
        let fieldEditor = filterField?.currentEditor()
        let responder: NSResponder? = fieldEditor != nil && fieldEditor === window.firstResponder
            ? filterField : window.firstResponder
        guard let current = controls.firstIndex(where: { $0 === responder }) else {
            return window.makeFirstResponder(backwards ? controls.last : controls.first)
        }
        let offset = backwards ? controls.count - 1 : 1
        return window.makeFirstResponder(controls[(current + offset) % controls.count])
    }

    private var visibleCount: Int { displayedRows?.count ?? rows.count }

    private func sourceIndex(for displayedIndex: Int) -> Int? {
        guard (0..<visibleCount).contains(displayedIndex) else { return nil }
        guard let displayedRows else { return displayedIndex }
        guard case .choice(let index) = displayedRows[displayedIndex] else { return nil }
        return index
    }

    private func displayedIndex(for sourceIndex: Int) -> Int? {
        guard let displayedRows else { return sourceIndex }
        return displayedRows.firstIndex(of: .choice(sourceIndex))
    }

    private func sectionTitle(at row: Int) -> String? {
        guard let displayedRows, displayedRows.indices.contains(row),
              case .section(let title) = displayedRows[row] else { return nil }
        return title
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visibleCount }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { sectionTitle(at: row) != nil }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        sectionTitle(at: row) == nil ? tableView.rowHeight : InterfaceMetrics.points(24)
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if let title = sectionTitle(at: row) {
            let view = NSTableCellView()
            let heading = label(title, size: 11, color: .secondaryLabelColor)
            heading.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(heading)
            NSLayoutConstraint.activate([
                heading.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
                heading.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -8),
                heading.centerYAnchor.constraint(equalTo: view.centerYAnchor)
            ])
            return view
        }
        guard let index = sourceIndex(for: row) else { return nil }
        let item = rows[index]
        let cell = CommandDiscoveryPresentation.row(title: item.title, category: item.detail, shortcut: "",
            enabled: item.isEnabled, icon: item.icon)
        cell.toolTip = item.help
        return cell
    }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        sourceIndex(for: row).map { rows[$0].isEnabled } ?? false
    }
    func tableViewSelectionDidChange(_ notification: Notification) { updateSelection() }

    private func configure(_ button: NSButton, for command: Button, selector: Selector) {
        button.title = command.title
        button.bezelStyle = .rounded
        InterfaceMetrics.setFont(button, base: .systemFont(ofSize: 12))
        button.target = self
        button.action = selector
        if let identifier = command.identifier { button.setAccessibilityIdentifier(identifier) }
    }

    private var selected: Row? {
        guard let index = sourceIndex(for: table.selectedRow), rows[index].isEnabled else { return nil }
        return rows[index]
    }
    var selectedValue: Value? { selected?.value }

    private func updateSelection() {
        emptySearchLabel?.isHidden = filterText.isEmpty || visibleCount > 0
        let row = selected
        let title = row?.confirmationTitle ?? primary.title
        if confirmButton.title != title { confirmButton.title = title }
        if let additional {
            let title = row?.additionalTitle ?? additional.title
            if additionalButton.title != title { additionalButton.title = title }
        }
        confirmButton.isEnabled = primary.choice(for: row?.value) != nil
        alternateButton.isEnabled = alternate?.choice(for: row?.value) != nil
        additionalButton.isEnabled = additional?.choice(for: row?.value) != nil
        selectionActionButton.isEnabled = selectionAction?.choice(for: row?.value) != nil
        optionButton?.isEnabled = row != nil
        if let preview, let previewHost, previewedRow != table.selectedRow {
            previewedRow = table.selectedRow
            previewHost.subviews.forEach { $0.removeFromSuperview() }
            if let row { pin(preview.makeView(row.value), inside: previewHost) }
        }
    }

    @objc private func cancel(_ sender: Any?) { finish(nil) }
    @objc private func accept(_ sender: Any?) { chooseSelection(with: primary) }
    @objc private func acceptAlternate(_ sender: Any?) { if let alternate { chooseSelection(with: alternate) } }
    @objc private func acceptAdditional(_ sender: Any?) { if let additional { chooseSelection(with: additional) } }
    @objc private func acceptSelectionAction(_ sender: Any?) { if let selectionAction { chooseSelection(with: selectionAction) } }
    @objc private func activateClickedRow(_ sender: Any?) {
        if table.clickedRow == table.selectedRow { chooseSelection(with: primary) }
    }
    private func chooseSelection(with command: Button) {
        guard let value = command.choice(for: selected?.value) else { return }
        finish(command.resolve(value, optionButton?.state == .on))
    }

    private func makeFilter(placeholder: String) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.sendsSearchStringImmediately = true
        field.sendsWholeSearchString = false
        field.maximumRecents = 0
        field.recentsAutosaveName = nil
        field.setAccessibilityIdentifier("choice-filter")
        field.setAccessibilityLabel(placeholder)
        InterfaceMetrics.setFont(field, base: .systemFont(ofSize: 12))
        let input = NativeQueryInput()
        input.onChange = { [weak self] in self?.filter($0) }
        input.onCommand = { [weak self] command in
            guard let self else { return false }
            switch command {
            case .submit: accept(nil)
            case .cancel: cancel(nil)
            case .up: moveFilterSelection(-1)
            case .down: moveFilterSelection(1)
            }
            return true
        }
        queryInput = input
        filterField = field
        field.delegate = input
        field.target = self
        field.action = #selector(filterChanged(_:))
        return field
    }

    @objc private func filterChanged(_ sender: NSSearchField) { filter(sender.stringValue) }

    private func makeSectionMenu(_ configuration: SectionFilter) -> NSPopUpButton {
        let menu = SectionMenu(frame: .zero, pullsDown: false)
        menu.addItems(withTitles: [configuration.allTitle] + sectionNames)
        if let initial = configuration.initialSection, let index = sectionNames.firstIndex(of: initial) {
            selectedSection = initial
            menu.selectItem(at: index + 1)
        }
        menu.setAccessibilityLabel(configuration.accessibilityLabel)
        menu.setAccessibilityIdentifier("choice-section-filter")
        menu.target = self
        menu.action = #selector(sectionChanged(_:))
        menu.setContentHuggingPriority(.required, for: .horizontal)
        menu.setContentCompressionResistancePriority(.required, for: .horizontal)
        InterfaceMetrics.setFont(menu, base: .systemFont(ofSize: 12))
        sectionMenu = menu
        return menu
    }

    @objc private func sectionChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem - 1
        let selection = sectionNames.indices.contains(index) ? sectionNames[index] : nil
        guard selection != selectedSection else { return }
        selectedSection = selection
        reloadFilteredRows()
    }

    private static func normalizedFilter(_ value: String) -> String {
        String(value.prefix(256)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func filter(_ value: String) {
        let query = Self.normalizedFilter(value)
        guard query != filterText else { return }
        filterText = query
        reloadFilteredRows()
    }

    private func reloadFilteredRows() {
        let previous = sourceIndex(for: table.selectedRow)
        updateRows(matching: filterText.split(whereSeparator: \.isWhitespace).map(String.init))
        previewedRow = nil
        table.allowsEmptySelection = true
        table.deselectAll(nil)
        table.reloadData()
        let proposed = previous.flatMap(displayedIndex(for:))
            ?? (0..<visibleCount).first { tableView(table, shouldSelectRow: $0) }
        if let proposed { selectFilterRow(proposed) }
        table.allowsEmptySelection = proposed == nil
        updateSelection()
    }

    private func updateRows(matching terms: [String]) {
        guard hasSections || !terms.isEmpty else { displayedRows = nil; return }
        var currentSection: String?
        var shown = [DisplayedRow]()
        for (index, row) in rows.enumerated() where (selectedSection == nil || row.section == selectedSection) && terms.allSatisfy({ term in
            row.title.localizedStandardContains(term) || row.detail.localizedStandardContains(term)
                || row.section?.localizedStandardContains(term) == true
                || row.searchTerms.contains { $0.localizedStandardContains(term) }
        }) {
            if selectedSection == nil, let section = row.section, section != currentSection { shown.append(.section(section)) }
            currentSection = row.section
            shown.append(.choice(index))
        }
        displayedRows = shown
    }

    private func moveFilterSelection(_ step: Int) {
        let start = table.selectedRow < 0 && step < 0 ? visibleCount - 1 : table.selectedRow + step
        for row in stride(from: start, to: step < 0 ? -1 : visibleCount, by: step) {
            if tableView(table, shouldSelectRow: row) { selectFilterRow(row); return }
        }
    }

    private func selectFilterRow(_ row: Int) {
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }
}
