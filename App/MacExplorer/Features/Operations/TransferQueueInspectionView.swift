import AppKit
import FileOperations

/// A bounded, virtualized queue inspector hosted in the existing compact card.
/// It is session UI; closing it never cancels or resumes work.
@MainActor
final class TransferQueueInspectionView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    var motion = BrowserMotionPreferences()
    var onClose: (() -> Void)?
    var onProgress: (() -> Void)?
    var onShowChoice: ((QueuedTransferChoice) -> Bool)?
    var onCancel: ((UUID) -> Void)?
    var onCancelSelectedWaiting: (([UUID]) -> Bool)?
    var onPauseOrResume: ((_ resume: Bool, _ pauseID: UUID?) -> Void)?
    var onStop: ((UUID) -> Void)?
    var onMoveWaiting: (([UUID], Int, [UUID]) -> Bool)?
    var onMoveWaitingToFront: (([UUID], [UUID]) -> Bool)?
    var onResult: ((UUID) -> Void)?
    var onClearFinished: ((Set<UUID>) -> Void)?
    private let titleField = label("Transfer queue", size: 13, weight: .semibold)
    private let summary = label("", size: 11, color: .secondaryLabelColor)
    private let pauseButton = NSButton(title: "Pause Queue", target: nil, action: nil)
    private let stopButton = NSButton(title: "Stop", target: nil, action: nil)
    private let table = QueueInspectionTableView()
    private let earlierButton = NSButton(title: "", target: nil, action: nil)
    private let laterButton = NSButton(title: "", target: nil, action: nil)
    private let progressButton = NSButton(title: "Progress", target: nil, action: nil)
    private let clearFinishedButton = NSButton(title: "Clear Finished", target: nil, action: nil)
    private let sessionNote = label("Waiting jobs stay in this session only.", size: 10, color: .secondaryLabelColor)
    private var rows: [Row] = []
    private var permitsResultInspection = false
    private var displayedResumeIntent = false
    private var displayedPauseID: UUID?
    private var displayedActiveID: UUID?
    private var displayedChoice: QueuedTransferChoice?
    private var displayedWaitingOrder: [UUID] = []
    private var displayedFinishedIDs: Set<UUID> = []
    #if DEBUG
    private(set) var fullReloadsForVerification = 0
    private(set) var movedRowsForVerification = 0
    var tableForVerification: NSTableView { table }
    var rowIDsForVerification: [UUID] { rows.map(\.id) }
    var summaryForVerification: String { summary.stringValue }
    func menuForVerification(row: Int) -> NSMenu? { queueMenu(row: row) }
    #endif

    private struct Row: Equatable {
        let id: UUID
        let title: String
        let detail: String
        let waiting: Bool
        let review: Bool
    }
    private struct PriorityIntent { let ids: [UUID]; let offset: Int; let order: [UUID] }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let closeButton = ActionButton(title: "Close") { [weak self] in self?.onClose?() }
        for button in [pauseButton, stopButton, closeButton, progressButton, clearFinishedButton, earlierButton, laterButton] {
            button.controlSize = .small; button.font = .systemFont(ofSize: 11); button.bezelStyle = .rounded
        }
        pauseButton.target = self; pauseButton.action = #selector(pauseOrResume(_:))
        stopButton.target = self; stopButton.action = #selector(stop(_:))
        progressButton.target = self; progressButton.action = #selector(progress(_:))
        clearFinishedButton.target = self; clearFinishedButton.action = #selector(clearFinished(_:))
        clearFinishedButton.toolTip = "Dismiss finished transfer results. File history and Undo remain available."
        clearFinishedButton.isHidden = true
        for (button, image, name, selector) in [
            (earlierButton, "arrow.up", "Move waiting transfers earlier", #selector(earlier(_:))),
            (laterButton, "arrow.down", "Move waiting transfers later", #selector(later(_:)))
        ] {
            button.image = NSImage(systemSymbolName: image, accessibilityDescription: name)
            button.imagePosition = .imageOnly; button.setAccessibilityLabel(name)
            button.toolTip = name + (button === earlierButton ? " (Option-Up)" : " (Option-Down)")
            button.target = self; button.action = selector
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = stack([titleField, spacer, pauseButton, stopButton, closeButton], orientation: .horizontal, spacing: 5)
        header.heightAnchor.constraint(equalToConstant: 24).isActive = true
        summary.maximumNumberOfLines = 2; summary.lineBreakMode = .byWordWrapping
        summary.heightAnchor.constraint(equalToConstant: 28).isActive = true
        for (id, width) in [("job", 266.0), ("action", 68.0)] {
            let column = NSTableColumn(identifier: .init(id)); column.width = width; table.addTableColumn(column)
        }
        table.headerView = nil; InterfaceMetrics.setRowHeight(table, base: 42); table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 4, height: 2)
        table.dataSource = self; table.delegate = self
        table.allowsMultipleSelection = true
        table.setAccessibilityLabel("Waiting transfers and recent results")
        table.setAccessibilityHelp("Select waiting transfers and use Option-Up or Option-Down to change priority. Use the context menu to cancel waiting transfers or dismiss finished results.")
        table.onMoveKey = { [weak self] in self?.moveSelection(offset: $0) ?? false }
        table.onRowMenu = { [weak self] in self?.queueMenu(row: $0) }
        let scroll = NSScrollView()
        scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        sessionNote.lineBreakMode = .byTruncatingTail
        sessionNote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let bottom = stack([sessionNote, NSView(), clearFinishedButton, earlierButton, laterButton, progressButton], orientation: .horizontal, spacing: 5)
        bottom.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let content = stack([header, summary, scroll, bottom], orientation: .vertical, spacing: 5)
        for child in content.arrangedSubviews { child.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
        pin(content, inside: self, inset: 12)
    }

    required init?(coder: NSCoder) { nil }
    nonisolated override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func cancelOperation(_ sender: Any?) { onClose?() }
    func consumeShortcut(_ event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor, window?.firstResponder === table, event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .option,
              event.keyCode == 126 || event.keyCode == 125 else { return false }
        table.keyDown(with: event); return true
    }

    func update(_ queue: ApplicationTransferQueue) {
        let state = queue.state
        displayedResumeIntent = state.isPaused
        displayedPauseID = queue.pauseID
        displayedActiveID = state.active?.id; displayedWaitingOrder = state.waiting.map(\.id)
        displayedChoice = queue.pendingChoice
        titleField.stringValue = if queue.reviewResult != nil { "Needs attention" }
            else if queue.activeQueueHold != nil { "Pausing after current" }
            else if state.active?.stopRequested == true { "Stopping" }
            else if state.isPaused && state.active == nil { "Queue paused" }
            else { "Transfer queue" }
        if let active = state.active, let job = queue.waitingDescription(active.id) {
            let hold = queue.activeQueueHold ?? (queue.reviewResult != nil ? "Needs attention" : nil)
            let stateTitle = if active.stopRequested { "Stopping" }
                else if displayedChoice != nil { "Waiting for choices" }
                else { "Running" }
            summary.stringValue = "\(stateTitle): \(job.title) · \(state.waiting.count) waiting"
                + (hold.map { " · " + $0 } ?? "")
            summary.toolTip = displayedChoice?.kind.prompt ?? job.detail
        } else {
            summary.stringValue = state.isPaused ? queue.pausedSummary
                : (state.waiting.isEmpty ? "No waiting transfers. Recent results are below."
                    : "\(state.waiting.count) waiting · Checking captured items.")
            summary.toolTip = nil
        }
        pauseButton.title = state.isPaused ? "Resume Queue" : (state.active != nil ? "Pause After Current" : "Pause Queue")
        pauseButton.toolTip = state.isPaused ? "Allow waiting transfers to start in queue order."
            : (state.active != nil ? "Let the running transfer finish and hold waiting jobs." : "Hold waiting transfers.")
        pauseButton.isEnabled = state.active?.stopRequested != true
            && (state.isPaused ? queue.canResume : state.outstandingCount > 0)
        stopButton.isHidden = state.active == nil
        stopButton.isEnabled = state.active?.stopRequested == false
        let actionsChanged = permitsResultInspection != queue.canInspectResults
        permitsResultInspection = queue.canInspectResults
        if let displayedChoice {
            progressButton.title = "Show Choices"
            progressButton.toolTip = displayedChoice.kind.prompt
            progressButton.isEnabled = queue.canShowChoice(displayedChoice) && onShowChoice != nil
        } else {
            progressButton.title = "Progress"
            progressButton.toolTip = nil
            progressButton.isEnabled = queue.presentation != nil
        }
        displayedFinishedIDs = queue.finishedResultIDs
        clearFinishedButton.isHidden = onClearFinished == nil || displayedFinishedIDs.isEmpty
        sessionNote.stringValue = if queue.reviewResult != nil && !queue.canInspectResults { "Review actions wait for the current operation." }
            else if queue.activeQueueHold != nil { "The current transfer is still running." }
            else if state.isPaused { "Resume starts waiting jobs in queue order." }
            else { "Waiting jobs stay in this session only." }
        sessionNote.toolTip = queue.reviewResult != nil && !queue.canInspectResults
            ? "The current operation is finishing. Review actions become available after its worker drains."
            : "Resume Queue does not retry, recover or change the reviewed job. Continue Remaining and Recovery are separate guarded actions."
        let waiting = state.waiting.compactMap { item -> Row? in
            guard let job = queue.waitingDescription(item.id) else { return nil }
            return Row(id: item.id, title: job.title + (item.phase == .preparing ? " · checking" : ""),
                detail: job.detail, waiting: true, review: false)
        }
        let recent = Array(queue.results.reversed())
        func resultRow(_ result: QueuedTransferResult) -> Row {
            let review = result.id == queue.reviewResultID
            return Row(id: result.id,
                title: (review ? "Review: " : "") + result.title + " · " + result.summary,
                detail: "From \(result.originDescription) → \(result.destination.path)", waiting: false, review: review)
        }
        let next = recent.filter { $0.id == queue.reviewResultID }.map(resultRow)
            + waiting + recent.filter { $0.id != queue.reviewResultID }.map(resultRow)
        apply(next, actionsChanged: actionsChanged)
        updateMovementControls()
    }

    private func apply(_ next: [Row], actionsChanged: Bool) {
        let previous = rows
        let selectedIDs = selectedRowIDs
        let oldIDs = previous.map(\.id), newIDs = next.map(\.id)
        rows = next
        var replacedRows = false
        if oldIDs != newIDs {
            let animates = motion.allows(.pages) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if animates && oldIDs.count == newIDs.count && Set(oldIDs) == Set(newIDs) {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = animates ? 0.22 * motion.mode.durationScale : 0
                    context.allowsImplicitAnimation = animates
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    var current = oldIDs
                    table.beginUpdates()
                    for index in newIDs.indices where current[index] != newIDs[index] {
                        guard let from = current.firstIndex(of: newIDs[index]) else { continue }
                        table.moveRow(at: from, to: index)
                        let id = current.remove(at: from); current.insert(id, at: index)
                        #if DEBUG
                        movedRowsForVerification += 1
                        #endif
                    }
                    table.endUpdates()
                }
            } else {
                // AppKit still slides moveRow in a zero-duration context. Off
                // and system Reduce Motion therefore replace this bounded list
                // immediately, retaining its selected identity below.
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0; context.allowsImplicitAnimation = false
                    table.reloadData()
                }
                replacedRows = true
                #if DEBUG
                fullReloadsForVerification += 1
                #endif
            }
            let selection = IndexSet(next.indices.filter { selectedIDs.contains(next[$0].id) })
            if selection.isEmpty { table.deselectAll(nil) }
            else { table.selectRowIndexes(selection, byExtendingSelection: false) }
        }
        guard !replacedRows else { return }
        let byID = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        let changed = IndexSet(next.indices.filter { byID[next[$0].id] != next[$0] || (actionsChanged && !next[$0].waiting) })
        if !changed.isEmpty { table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns)) }
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateMovementControls() }
    private var selectedWaitingIDs: [UUID]? {
        let selection = table.selectedRowIndexes
        guard !selection.isEmpty, selection.allSatisfy({ rows.indices.contains($0) && rows[$0].waiting }) else { return nil }
        return selection.map { rows[$0].id }
    }
    private func updateMovementControls() {
        let ids = selectedWaitingIDs ?? []
        earlierButton.isEnabled = canMove(ids, offset: -1)
        laterButton.isEnabled = canMove(ids, offset: 1)
    }
    private func canMove(_ ids: [UUID], offset: Int) -> Bool {
        guard onMoveWaiting != nil, !ids.isEmpty else { return false }
        let selected = Set(ids)
        return displayedWaitingOrder.indices.contains { index in
            let neighbor = index + offset
            return displayedWaitingOrder.indices.contains(neighbor) && selected.contains(displayedWaitingOrder[index])
                && !selected.contains(displayedWaitingOrder[neighbor])
        }
    }
    @discardableResult private func moveSelection(offset: Int) -> Bool {
        guard let ids = selectedWaitingIDs, canMove(ids, offset: offset) else { return false }
        return move(.init(ids: ids, offset: offset, order: displayedWaitingOrder))
    }
    private func move(_ intent: PriorityIntent) -> Bool {
        guard onMoveWaiting?(intent.ids, intent.offset, intent.order) == true else {
            sessionNote.stringValue = "Queue changed. Select the waiting transfers again."; return false
        }
        return true
    }
    private var selectedRowIDs: Set<UUID> {
        Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
    }
    private func queueMenu(row: Int) -> NSMenu? {
        guard rows.indices.contains(row) else { return nil }
        if rows[row].waiting { return waitingMenu(row: row) }
        guard onClearFinished != nil else { return nil }
        let ids = table.selectedRowIndexes.contains(row) ? selectedRowIDs : [rows[row].id]
        guard !ids.isEmpty, ids.isSubset(of: displayedFinishedIDs) else { return nil }
        let menu = NSMenu(title: "Finished transfers")
        let item = menu.addItem(withTitle: ids.count == 1 ? "Dismiss Result" : "Dismiss \(ids.count) Results",
            action: #selector(dismissFinished(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = ids
        return menu
    }
    @objc private func dismissFinished(_ item: NSMenuItem) {
        guard item.isEnabled, let ids = item.representedObject as? Set<UUID>, ids.isSubset(of: displayedFinishedIDs),
              ids.count == 1 || ids == selectedRowIDs,
              let window, window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor else { return }
        onClearFinished?(ids)
    }
    private func waitingMenu(row: Int) -> NSMenu? {
        let ids: [UUID]
        if table.selectedRowIndexes.count > 1 {
            guard table.selectedRowIndexes.contains(row), let selection = selectedWaitingIDs else { return nil }
            ids = selection
        } else { ids = [rows[row].id] }
        let menu = NSMenu(title: "Waiting transfers"); menu.autoenablesItems = false
        for (title, offset) in [("Move Earlier", -1), ("Move Later", 1)] {
            let item = menu.addItem(withTitle: title, action: #selector(performPriority(_:)), keyEquivalent: "")
            item.target = self; item.representedObject = PriorityIntent(ids: ids, offset: offset, order: displayedWaitingOrder)
            item.isEnabled = canMove(ids, offset: offset)
        }
        if onMoveWaitingToFront != nil {
            let topItem = menu.addItem(withTitle: "Run Next (Move to Top)", action: #selector(performMoveToFront(_:)), keyEquivalent: "")
            topItem.target = self
            topItem.representedObject = PriorityIntent(ids: ids, offset: 0, order: displayedWaitingOrder)
            topItem.isEnabled = canMove(ids, offset: -1)
        }
        if ids.count > 1, onCancelSelectedWaiting != nil {
            menu.addItem(.separator())
            let item = menu.addItem(withTitle: "Cancel \(ids.count) Waiting Transfers",
                action: #selector(cancelSelectedWaiting(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = ids
        }
        return menu
    }
    @objc private func cancelSelectedWaiting(_ item: NSMenuItem) {
        guard item.isEnabled, let ids = item.representedObject as? [UUID],
              let window, window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor else { return }
        guard let selectedWaitingIDs, Set(selectedWaitingIDs) == Set(ids),
              onCancelSelectedWaiting?(ids) == true else {
            sessionNote.stringValue = "The selected transfers changed. Select the waiting transfers again."
            return
        }
    }

    @objc private func performPriority(_ item: NSMenuItem) {
        guard item.isEnabled, let intent = item.representedObject as? PriorityIntent, selectedWaitingIDs == intent.ids else { return }
        _ = move(intent)
    }
    @objc private func performMoveToFront(_ item: NSMenuItem) {
        guard item.isEnabled, let intent = item.representedObject as? PriorityIntent,
              onMoveWaitingToFront?(intent.ids, intent.order) == true else {
            sessionNote.stringValue = "Queue changed. Select the waiting transfers again."
            return
        }
    }
    @objc private func earlier(_ sender: Any?) { _ = moveSelection(offset: -1) }
    @objc private func later(_ sender: Any?) { _ = moveSelection(offset: 1) }

    func focusPrimaryAction() { window?.makeFirstResponder(pauseButton.isEnabled ? pauseButton : table) }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let item = rows[row]
        if tableColumn?.identifier.rawValue == "action" {
            let button = ActionButton(title: item.waiting ? "Cancel" : (item.review ? "Review" : "Results")) { [weak self] in
                if item.waiting { self?.onCancel?(item.id) } else { self?.onResult?(item.id) }
            }
            button.controlSize = .small; button.bezelStyle = .recessed; button.font = .systemFont(ofSize: 11)
            button.isEnabled = item.waiting || permitsResultInspection
            button.setAccessibilityLabel((item.waiting ? "Cancel waiting " : "Inspect result ") + item.title)
            return button
        }
        let title = label(item.title, size: 11)
        let detail = label(item.detail, size: 10, color: .secondaryLabelColor)
        title.lineBreakMode = .byTruncatingMiddle; detail.lineBreakMode = .byTruncatingMiddle
        let content = stack([title, detail], orientation: .vertical, spacing: 2)
        content.toolTip = item.title + "\n" + item.detail
        return content
    }

    @objc private func pauseOrResume(_ sender: Any?) { onPauseOrResume?(displayedResumeIntent, displayedPauseID) }
    @objc private func stop(_ sender: Any?) { if let displayedActiveID, stopButton.isEnabled { onStop?(displayedActiveID) } }
    @objc private func progress(_ sender: Any?) {
        if let displayedChoice {
            if onShowChoice?(displayedChoice) != true { sessionNote.stringValue = "The transfer choice is no longer available." }
        } else { onProgress?() }
    }
    @objc private func clearFinished(_ sender: Any?) {
        if !clearFinishedButton.isHidden { onClearFinished?(displayedFinishedIDs) }
    }
}

@MainActor private final class QueueInspectionTableView: NSTableView {
    var onMoveKey: ((Int) -> Bool)?
    var onRowMenu: ((Int) -> NSMenu?)?
    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .option,
           event.keyCode == 126 || event.keyCode == 125 {
            _ = onMoveKey?(event.keyCode == 126 ? -1 : 1); return
        }
        super.keyDown(with: event)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0 else { return nil }
        if !selectedRowIndexes.contains(row) {
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        return onRowMenu?(row)
    }
}
