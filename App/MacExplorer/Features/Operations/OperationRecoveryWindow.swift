import AppKit
import FileOperations

/// A review surface only. All inverse filesystem work stays in the operation engine.
@MainActor
final class OperationRecoveryWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private let detail = NSTextView()
    private let summary = label("")
    private let selectionHeading = label("Select an operation", size: 16)
    private let selectionExplanation = NSTextField(wrappingLabelWithString: "")
    private let logsButton = NSButton(title: "App Logs…", target: nil, action: nil)
    private let acknowledgeButton = NSButton(title: "Dismiss Reminder", target: nil, action: nil)
    private let dismissAllButton = NSButton(title: "Dismiss All Reminders", target: nil, action: nil)
    enum ReminderFailure: Error { case capacity }
    private enum Filter: Int, CaseIterable { case attention, undo, history }
    private let filter = NSSegmentedControl(labels: ["Needs Attention", "Undo", "History"], trackingMode: .selectOne, target: nil, action: nil)
    private let search = NSSearchField()
    private var searchTask: Task<[OperationRecoveryRecord], Never>?
    private var searchRevision = UUID()
    private var searchSelection: (primary: UUID?, records: Set<UUID>)?
    private struct SearchPresentation: Equatable {
        let section: Filter
        let query: String
    }
    private var displayedSearch: SearchPresentation?
    private let detailsToggle = NSButton(checkboxWithTitle: "Details & recovery storage", target: nil, action: nil)
    private let advanced = NSStackView()
    private var allRecords: [OperationRecoveryRecord] = []
    private var attentionRecords: [OperationRecoveryRecord] = []
    private var acknowledgedSelection: OperationRecoveryRecord?
    private var hasMoreHistory = false
    private var hasMoreAttention = false
    private var historyNeedsRefresh = false
    private var acknowledged: Set<OperationReviewAcknowledgement> = []
    private let undoButton = NSButton()
    private let recoverButton = NSButton()
    private let reviewCopiesButton = NSButton()
    private let checkLocationsButton = NSButton(title: "Check Locations", target: nil, action: nil)
    private let verifyOutputButton = NSButton(title: "Verify Output", target: nil, action: nil)
    private let locationsButton = NSButton(title: "Show Recorded Paths in Finder", target: nil, action: nil)
    private let recordedPathsButton = NSButton(title: "Show Recorded Paths in Finder", target: nil, action: nil)
    private let cleanupButton = NSButton()
    private let checkStorageButton = NSButton(title: "Check Recovery Storage", target: nil, action: nil)
    private let storageStatus = label("", size: 12, color: .secondaryLabelColor)
    private let loadMoreButton = NSButton()
    private let listActions = NSStackView()
    private let prepareHistoryButton = NSButton()
    private let onUndo: (OperationRecoveryRecord) -> Void
    private let onRecover: (OperationRecoveryRecord) -> Void
    private let onRefresh: () -> Void
    private let onCleanup: (RecoveryRetentionRecord) -> Void
    private let onCompact: () -> Void
    private let onInspectRetention: (UUID) -> Void
    private let onLoadMore: () -> Void
    private let onReviewCopiedFiles: (OperationRecoveryRecord) -> Void
    private let onPrepareHistory: () -> Void
    private let onReviewGrouping: ((OperationRecoveryRecord) -> Void)?
    private let onReviewTextVersions: ((OperationRecoveryRecord) -> Void)?
    private let onCheckTrashRestore: ((OperationRecoveryRecord) -> Void)?
    private let onCheckLocations: ((OperationRecoveryRecord) async throws -> OperationRecoveryLocationReport)?
    private let onVerifyOutcome: ((OperationRecoveryRecord, OperationRecoveryLocationReport.Verification) async throws -> Void)?
    private let onShowLogs: ((OperationRecoveryRecord) -> Void)?
    private let onSetAcknowledged: (([OperationRecoveryRecord], Bool) async throws -> Set<OperationReviewAcknowledgement>)?
    private let onDismissAllReminders: (() async throws -> Set<OperationReviewAcknowledgement>)?
    private var reminderTask: Task<Void, Never>?
    private var reminderNotice: String?
    var onSelectedRecordChange: ((UUID?) -> Void)?
    var onClose: (() -> Void)?
    private(set) var isClosed = true
    private var retention: [UUID: RecoveryRetentionRecord] = [:]
    private enum StorageCheckState: Equatable { case checking, unavailable }
    private var storageCheck: (id: UUID, state: StorageCheckState)?
    private var records: [OperationRecoveryRecord] = []
    private var refusedEntries: [URL] = []
    private var requestedRecordID: UUID?
    private var requestedRecordMessage: String?
    private var trashRestoreCheck: (id: UUID, message: String)?
    private var locationCheckTask: Task<Void, Never>?
    private var locationCheckGeneration = UUID()
    private var locationCheckSelection: OperationRecoveryLocationRequest?
    private var checkedLocations: OperationRecoveryLocationReport?
    private var locationCheckFailed = false
    private var revealingItems = false
    private var verifyingOutput = false
    private var outputVerificationNote: String?
    private var isUpdatingSelection = false
    private var hasChosenInitialFilter = false
    private var selectedFilter: Filter { Filter(rawValue: filter.selectedSegment) ?? .history }
    private var selectedRecords: [OperationRecoveryRecord] {
        guard requestedRecordMessage == nil else { return [] }
        return table.selectedRowIndexes.compactMap { records.indices.contains($0) ? records[$0] : nil }
    }
    private var selected: OperationRecoveryRecord? {
        table.numberOfSelectedRows == 1 ? selectedRecords.first : nil
    }
    private var searchTerm: String { search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var recordedPaths: [URL] { selected?.locations ?? (searchTerm.isEmpty ? refusedEntries : []) }
    #if DEBUG
    var revealFoundItemsForVerification: (([URL]) -> Void)?
    var isSearchingForVerification: Bool { searchTask != nil }
    #endif
    var selectedRecordID: UUID? { selected?.id }
    var recordIDToKeepOnRefresh: UUID? {
        guard !isClosed, requestedRecordMessage == nil else { return nil }
        return selectedRecordID ?? searchSelection?.primary
    }
    var isShowingAttention: Bool { !isClosed && selectedFilter == .attention }
    var selectedStorageRecordID: UUID? {
        isClosed || advanced.isHidden ? nil : selected?.id
    }
    var selectedLocationCheck: OperationRecoveryLocationRequest? { selected?.locationCheck }
    func acknowledgedSummary(for id: UUID) -> OperationRecoveryRecord? {
        guard let record = acknowledgedSelection, record.id == id, isAcknowledged(record) else { return nil }
        return record
    }
    private static func holdsOrdinaryTrash(_ record: OperationRecoveryRecord) -> Bool {
        !NativeLocalProtectionPolicy.permitsTrashRecovery(record)
    }

    init(onUndo: @escaping (OperationRecoveryRecord) -> Void,
         onRecover: @escaping (OperationRecoveryRecord) -> Void, onRefresh: @escaping () -> Void,
         onCleanup: @escaping (RecoveryRetentionRecord) -> Void = { _ in }, onCompact: @escaping () -> Void = {},
         onInspectRetention: @escaping (UUID) -> Void = { _ in }, onLoadMore: @escaping () -> Void = {},
         onReviewCopiedFiles: @escaping (OperationRecoveryRecord) -> Void = { _ in },
         onPrepareHistory: @escaping () -> Void = {},
         onReviewGrouping: ((OperationRecoveryRecord) -> Void)? = nil,
         onReviewTextVersions: ((OperationRecoveryRecord) -> Void)? = nil,
         onCheckTrashRestore: ((OperationRecoveryRecord) -> Void)? = nil,
         onCheckLocations: ((OperationRecoveryRecord) async throws -> OperationRecoveryLocationReport)? = nil,
         onVerifyOutcome: ((OperationRecoveryRecord, OperationRecoveryLocationReport.Verification) async throws -> Void)? = nil,
         onShowLogs: ((OperationRecoveryRecord) -> Void)? = nil,
         onSetAcknowledged: (([OperationRecoveryRecord], Bool) async throws -> Set<OperationReviewAcknowledgement>)? = nil,
         onDismissAllReminders: (() async throws -> Set<OperationReviewAcknowledgement>)? = nil) {
        self.onUndo = onUndo; self.onRecover = onRecover; self.onRefresh = onRefresh
        self.onCleanup = onCleanup; self.onCompact = onCompact
        self.onInspectRetention = onInspectRetention
        self.onLoadMore = onLoadMore
        self.onReviewCopiedFiles = onReviewCopiedFiles
        self.onPrepareHistory = onPrepareHistory
        self.onReviewGrouping = onReviewGrouping
        self.onReviewTextVersions = onReviewTextVersions
        self.onCheckTrashRestore = onCheckTrashRestore
        self.onCheckLocations = onCheckLocations
        self.onVerifyOutcome = onVerifyOutcome
        self.onShowLogs = onShowLogs
        self.onSetAcknowledged = onSetAcknowledged
        self.onDismissAllReminders = onDismissAllReminders
        let window = ToolWindowChrome.makeWindow(title: "Operation Recovery",
            size: .init(width: 820, height: 650), minimumSize: .init(width: 780, height: 600),
            styleMask: [.titled, .closable, .resizable])
        super.init(window: window)
        window.delegate = self
        for (id, title, width) in [("when", "When", 185.0), ("operation", "Operation", 160.0), ("state", "Status", 320.0)] {
            let column = NSTableColumn(identifier: .init(id)); column.title = title; column.width = width
            table.addTableColumn(column)
        }
        table.dataSource = self; table.delegate = self
        table.allowsMultipleSelection = true; InterfaceMetrics.setRowHeight(table, base: 27)
        table.setAccessibilityLabel("Recoverable file operations")
        let listing = NSScrollView(); listing.documentView = table; listing.hasVerticalScroller = true
        listing.heightAnchor.constraint(greaterThanOrEqualToConstant: 170).isActive = true
        let details = NSScrollView(); details.documentView = detail; details.hasVerticalScroller = true
        detail.isEditable = false; detail.isSelectable = true
        detail.isRichText = false; InterfaceMetrics.setFont(detail, base: .systemFont(ofSize: 12))
        detail.autoresizingMask = [.width]; detail.textContainer?.widthTracksTextView = true
        detail.textContainerInset = NSSize(width: 8, height: 8)
        details.heightAnchor.constraint(greaterThanOrEqualToConstant: 80).isActive = true
        let detailHeight = details.heightAnchor.constraint(equalToConstant: 130)
        detailHeight.priority = .defaultHigh; detailHeight.isActive = true
        undoButton.title = "Undo Selected"; undoButton.bezelStyle = .rounded
        undoButton.target = self; undoButton.action = #selector(undoSelected(_:))
        recoverButton.title = "Restore Original State"; recoverButton.bezelStyle = .rounded
        recoverButton.target = self; recoverButton.action = #selector(recoverSelected(_:))
        reviewCopiesButton.title = "Review Copied Files…"; reviewCopiesButton.bezelStyle = .rounded
        reviewCopiesButton.target = self; reviewCopiesButton.action = #selector(reviewCopiedFiles(_:))
        reviewCopiesButton.isHidden = true
        let refresh = ActionButton(title: "Refresh", action: onRefresh)
        locationsButton.target = self; locationsButton.action = #selector(showLocations(_:))
        locationsButton.bezelStyle = .rounded
        locationsButton.setAccessibilityIdentifier("operation-recovery-reveal-locations")
        recordedPathsButton.target = self; recordedPathsButton.action = #selector(showRecordedPaths(_:))
        recordedPathsButton.bezelStyle = .rounded
        recordedPathsButton.toolTip = "Open recorded paths as clues about where to look."
        checkLocationsButton.target = self; checkLocationsButton.action = #selector(checkLocations(_:))
        checkLocationsButton.bezelStyle = .rounded; checkLocationsButton.isHidden = true
        checkLocationsButton.setAccessibilityIdentifier("operation-recovery-check-locations")
        checkLocationsButton.toolTip = "Check which item is at each recorded location."
        verifyOutputButton.target = self; verifyOutputButton.action = #selector(verifyOutput(_:))
        verifyOutputButton.bezelStyle = .rounded; verifyOutputButton.isHidden = true
        verifyOutputButton.setAccessibilityIdentifier("operation-recovery-verify-output")
        verifyOutputButton.toolTip = "Check the existing output’s contents and protection, then record the verified result."
        let buttons = stack([undoButton, recoverButton, reviewCopiesButton, checkLocationsButton, verifyOutputButton,
            refresh, locationsButton], orientation: .horizontal)
        cleanupButton.title = "Move Recovery Copies to Trash…"; cleanupButton.bezelStyle = .rounded
        cleanupButton.target = self; cleanupButton.action = #selector(cleanupSelected(_:))
        checkStorageButton.bezelStyle = .rounded
        checkStorageButton.target = self; checkStorageButton.action = #selector(checkSelectedStorage(_:))
        checkStorageButton.setAccessibilityIdentifier("operation-recovery-check-storage")
        storageStatus.setAccessibilityIdentifier("operation-recovery-storage-status")
        storageStatus.maximumNumberOfLines = 2
        storageStatus.lineBreakMode = .byWordWrapping
        let compact = ActionButton(title: "Compact Journal Metadata", action: onCompact)
        loadMoreButton.title = "Load Earlier Operations"; loadMoreButton.bezelStyle = .rounded
        loadMoreButton.target = self; loadMoreButton.action = #selector(loadMore(_:))
        loadMoreButton.setAccessibilityIdentifier("operation-recovery-load-earlier")
        loadMoreButton.isHidden = true
        let maintenance = stack([checkStorageButton, cleanupButton, compact, recordedPathsButton], orientation: .horizontal)
        let help = label("Recovery copies support Undo and restoration. Cleanup checks the retained copies before moving them to Trash; it ends Undo for that operation. Reported size may differ from space reclaimed.", size: 12, color: .secondaryLabelColor)
        help.maximumNumberOfLines = 2
        prepareHistoryButton.title = "Prepare History for Review…"; prepareHistoryButton.bezelStyle = .rounded
        prepareHistoryButton.target = self; prepareHistoryButton.action = #selector(prepareHistory(_:))
        prepareHistoryButton.isHidden = true
        prepareHistoryButton.setAccessibilityIdentifier("prepare-operation-history")
        filter.selectedSegment = Filter.history.rawValue; filter.target = self; filter.action = #selector(changeFilter(_:))
        filter.setAccessibilityLabel("File operation filter")
        filter.setAccessibilityIdentifier("operation-recovery-filter")
        search.placeholderString = "Find loaded operations"
        search.setAccessibilityLabel("Find loaded operations")
        search.setAccessibilityIdentifier("operation-recovery-search")
        search.sendsSearchStringImmediately = true
        search.maximumRecents = 0
        search.target = self; search.action = #selector(changeSearch(_:))
        search.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        filter.setContentHuggingPriority(.required, for: .horizontal)
        dismissAllButton.target = self; dismissAllButton.action = #selector(dismissShownReminders(_:))
        dismissAllButton.controlSize = .small
        dismissAllButton.setAccessibilityIdentifier("operation-recovery-dismiss-all")
        dismissAllButton.isHidden = true
        let filters = stack([filter, search], orientation: .horizontal, spacing: 12)
        listActions.orientation = .horizontal
        listActions.spacing = 12
        listActions.addArrangedSubview(loadMoreButton)
        listActions.addArrangedSubview(dismissAllButton)
        listActions.isHidden = true
        detailsToggle.target = self; detailsToggle.action = #selector(toggleDetails(_:))
        detailsToggle.setAccessibilityIdentifier("operation-recovery-details")
        advanced.orientation = .vertical; advanced.alignment = .leading; advanced.spacing = 10
        for view in [storageStatus, details, help, maintenance] { advanced.addArrangedSubview(view) }
        advanced.isHidden = true
        selectionHeading.font = .systemFont(ofSize: 16, weight: .semibold)
        logsButton.bezelStyle = .rounded; logsButton.target = self
        logsButton.action = #selector(showSelectedLogs(_:))
        logsButton.isHidden = onShowLogs == nil
        logsButton.toolTip = "Review the retained app logs linked to this operation. Older logs may no longer be available."
        acknowledgeButton.bezelStyle = .rounded; acknowledgeButton.target = self
        acknowledgeButton.action = #selector(toggleAcknowledgement(_:))
        acknowledgeButton.isHidden = true
        acknowledgeButton.setAccessibilityIdentifier("operation-recovery-acknowledge")
        let headingRow = stack([selectionHeading, acknowledgeButton, logsButton], orientation: .horizontal, spacing: 12)
        selectionHeading.setContentHuggingPriority(.defaultLow, for: .horizontal)
        selectionHeading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        logsButton.setContentHuggingPriority(.required, for: .horizontal)
        logsButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        selectionHeading.lineBreakMode = .byTruncatingTail
        selectionExplanation.textColor = .secondaryLabelColor; selectionExplanation.maximumNumberOfLines = 0
        let layout = stack([summary, filters, prepareHistoryButton, listing, listActions,
                            headingRow, selectionExplanation, buttons, detailsToggle, advanced], orientation: .vertical, spacing: 12)
        layout.alignment = .leading
        guard let content = window.contentView else { return }
        pin(layout, inside: content, inset: 16)
        for view in [summary, filters, listing, headingRow, selectionExplanation, advanced] {
            view.widthAnchor.constraint(equalTo: layout.widthAnchor).isActive = true
        }
        for view in [storageStatus, details, help] { view.widthAnchor.constraint(equalTo: advanced.widthAnchor).isActive = true }
        ToolWindowChrome.install(in: window)
        ToolWindowChrome.position(window, relativeTo: NSApplication.shared.mainWindow)
    }

    required init?(coder: NSCoder) { nil }
    func beginReview() { isClosed = false; if let window { ToolWindowCloseMotion.cancel(window) } }
    func windowShouldClose(_ sender: NSWindow) -> Bool { ToolWindowCloseMotion.shouldClose(sender) }
    @objc private func toggleDetails(_ sender: Any?) {
        advanced.isHidden = detailsToggle.state != .on
        if !advanced.isHidden {
            if let window, window.frame.height < 820 {
                let visible = window.screen?.visibleFrame ?? window.frame
                let height = min(820, visible.height - 24)
                var frame = window.frame
                frame.origin.y -= max(0, height - frame.height); frame.size.height = max(frame.height, height)
                frame.origin.y = max(visible.minY, frame.origin.y)
                let motion = InterfacePresentation.shared.motion
                window.setFrame(frame, display: true, animate: motion.allows(.pages) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            }
            ToolContentMotion.reveal(advanced)
        }
        updateSelection()
        if let selectedStorageRecordID { onInspectRetention(selectedStorageRecordID) }
    }
    private static func permitsUndo(_ record: OperationRecoveryRecord) -> Bool {
        record.canUndo && !holdsOrdinaryTrash(record)
    }
    private func isAcknowledged(_ record: OperationRecoveryRecord) -> Bool {
        record.acknowledgement.map(acknowledged.contains) == true
    }
    private func includes(_ record: OperationRecoveryRecord, in section: Filter) -> Bool {
        switch section {
        case .attention: record.requiresReviewAttention && !isAcknowledged(record)
        case .undo: Self.permitsUndo(record)
        case .history: true
        }
    }
    private func showRequestedRecord(_ record: OperationRecoveryRecord) {
        if !includes(record, in: selectedFilter) {
            let section = Filter.allCases.first { includes(record, in: $0) } ?? .history
            filter.selectedSegment = section.rawValue
        }
    }
    @objc private func changeFilter(_ sender: Any?) {
        hasChosenInitialFilter = true
        reminderNotice = nil
        requestedRecordID = nil; requestedRecordMessage = nil
        applyFilter(preserving: selected?.id)
        if let selectedStorageRecordID { onInspectRetention(selectedStorageRecordID) }
    }
    @objc private func changeSearch(_ sender: Any?) {
        guard !isClosed else { return }
        let selectedID = selected?.id ?? searchSelection?.primary
        requestedRecordID = nil; requestedRecordMessage = nil
        applyFilter(preserving: selectedID)
    }
    private func applyFilter(preserving selectedID: UUID?) {
        let section = selectedFilter
        var candidates = allRecords
        if section == .attention {
            let recentIDs = Set(allRecords.map(\.id))
            candidates += attentionRecords.filter { !recentIDs.contains($0.id) }
            candidates.sort {
                if $0.createdAt == $1.createdAt { return $0.id.uuidString > $1.id.uuidString }
                return $0.createdAt > $1.createdAt
            }
        } else if section == .history, let id = acknowledgedSelection?.id, let record = acknowledgedSummary(for: id),
                  !allRecords.contains(where: { $0.id == id }) {
            candidates.append(record)
        }
        loadMoreButton.title = section == .attention ? "Load Earlier Reviews" : "Load Earlier Operations"
        loadMoreButton.isHidden = !(section == .attention ? hasMoreAttention : hasMoreHistory)
        loadMoreButton.isEnabled = !historyNeedsRefresh
        let scoped = candidates.filter { includes($0, in: section) }
        let preferred = selectedID ?? searchSelection?.primary
        let selection = Set(selectedRecords.map(\.id))
        let retained = selection.isEmpty ? searchSelection?.records ?? [] : selection
        cancelSearch()
        let query = searchTerm
        guard !query.isEmpty else {
            displayedSearch = nil
            showRecords(scoped, preserving: preferred, retaining: retained)
            return
        }
        searchSelection = (preferred, retained)
        let presentation = SearchPresentation(section: section, query: query)
        let revision = searchRevision
        let task = Task.detached(priority: .userInitiated) {
            do { try await Task.sleep(for: .milliseconds(120)) }
            catch { return [OperationRecoveryRecord]() }
            return scoped.filter { record in
                guard !Task.isCancelled else { return false }
                if record.operation.localizedStandardContains(query) { return true }
                for url in record.locations {
                    guard !Task.isCancelled else { return false }
                    if url.path.localizedStandardContains(query) { return true }
                }
                return false
            }
        }
        searchTask = task
        if displayedSearch == presentation {
            // Keep existing matches visible through a refresh. Any row that
            // stays visible uses this refresh's record and its same search text.
            let previous = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let existingMatches = scoped.filter { record in
                guard let old = previous[record.id] else { return false }
                return old.operation == record.operation && old.locations == record.locations
            }
            showRecords(existingMatches, preserving: preferred, retaining: retained)
        } else {
            displayedSearch = nil
            showRecords([], preserving: nil)
        }
        Task { [weak self] in
            let matches = await task.value
            guard let self, !isClosed, searchRevision == revision else { return }
            let currentSelection = Set(selectedRecords.map(\.id))
            let currentPrimary = selectedRecordID
            searchTask = nil; searchSelection = nil; displayedSearch = presentation
            showRecords(matches, preserving: currentSelection.isEmpty ? preferred : currentPrimary,
                retaining: currentSelection.isEmpty ? retained : currentSelection)
        }
    }

    private func cancelSearch() {
        searchTask?.cancel(); searchTask = nil; searchRevision = UUID(); searchSelection = nil
    }

    private func showRecords(_ visible: [OperationRecoveryRecord], preserving selectedID: UUID?, retaining: Set<UUID> = []) {
        let oldUpdating = isUpdatingSelection; isUpdatingSelection = true
        defer { isUpdatingSelection = oldUpdating }
        records = visible
        table.reloadData()
        if requestedRecordMessage != nil { table.deselectAll(nil) }
        else {
            let indices = IndexSet(records.indices.filter { records[$0].id == selectedID || retaining.contains(records[$0].id) })
            if !indices.isEmpty { table.selectRowIndexes(indices, byExtendingSelection: false) }
            else if !records.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
            else { table.deselectAll(nil) }
        }
        updateSelection()
    }
    override func close() {
        super.close()
        // A controller reused for a hidden check may already have a closed
        // native window. Retire the review even if AppKit sends no notification.
        finishReview()
    }

    func windowWillClose(_ notification: Notification) { finishReview() }

    private func finishReview() {
        guard !isClosed else { return }
        isClosed = true; trashRestoreCheck = nil; resetLocationCheck()
        reminderTask?.cancel(); reminderTask = nil; reminderNotice = nil
        cancelSearch(); displayedSearch = nil; search.stringValue = ""
        acknowledgedSelection = nil
        requestedRecordID = nil; requestedRecordMessage = nil
        storageCheck = nil
        detailsToggle.state = .off; advanced.isHidden = true
        onClose?()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard revealingItems else { return }
        locationCheckTask?.cancel(); locationCheckTask = nil
        locationCheckGeneration = UUID(); revealingItems = false
        updateSelection()
    }

    private func resetLocationCheck() {
        locationCheckTask?.cancel(); locationCheckTask = nil
        locationCheckGeneration = UUID()
        locationCheckSelection = nil; checkedLocations = nil; locationCheckFailed = false; revealingItems = false
        verifyingOutput = false; outputVerificationNote = nil
    }

    func cancelLocationCheck() { resetLocationCheck(); updateSelection() }

    /// Keep the requested job selected through asynchronous inspection. Never
    /// substitute the newest unrelated record while that job is loading.
    func requestSelection(recordID: UUID) {
        isUpdatingSelection = true
        defer { isUpdatingSelection = false }
        requestedRecordID = recordID
        requestedRecordMessage = "Loading the requested operation. No recovery action has started."
        let wasSearching = !searchTerm.isEmpty
        search.stringValue = ""
        if let record = knownRecord(recordID) {
            showRequestedRecord(record)
            applyFilter(preserving: recordID)
        } else if wasSearching { applyFilter(preserving: nil) }
        selectRequestedRecord()
    }

    func isRequestingRecord(_ id: UUID) -> Bool { !isClosed && requestedRecordID == id }

    func confirmRequestedRecord(_ id: UUID) {
        if isRequestingRecord(id) { requestedRecordMessage = nil }
    }

    func showRequestedRecordUnavailable(_ message: String) {
        isUpdatingSelection = true
        defer { isUpdatingSelection = false }
        requestedRecordMessage = message
        table.deselectAll(nil)
        updateSelection()
    }

    private func knownRecord(_ id: UUID) -> OperationRecoveryRecord? {
        allRecords.first { $0.id == id } ?? attentionRecords.first { $0.id == id }
            ?? acknowledgedSummary(for: id)
    }

    func showAttentionPageUnavailable() {
        guard isShowingAttention else { return }
        summary.stringValue = "Earlier reviews couldn’t be loaded. Use Refresh to try again."
    }

    func showTrashRestoreCheck(_ message: String) {
        guard !isClosed, let selectedRecordID else { return }
        trashRestoreCheck = (selectedRecordID, message)
        summary.stringValue = message
        updateSelection()
    }

    private func selectRequestedRecord() {
        if requestedRecordMessage == nil, let id = requestedRecordID, let row = records.firstIndex(where: { $0.id == id }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            table.scrollRowToVisible(row)
        } else { table.deselectAll(nil) }
        updateSelection()
    }

    func update(records: [OperationRecoveryRecord], refusedEntries: [URL], hasMore: Bool = false,
                unfinishedCount: Int = 0, historyMessage: String? = nil, canPrepareHistory: Bool = false,
                acknowledged: Set<OperationReviewAcknowledgement> = [],
                attentionRecords: [OperationRecoveryRecord] = [], hasMoreAttention: Bool = false,
                historyNeedsRefresh: Bool = false) {
        isUpdatingSelection = true
        defer { isUpdatingSelection = false }
        let selectedID = selected?.id
        allRecords = records
        self.attentionRecords = attentionRecords
        hasMoreHistory = hasMore
        self.hasMoreAttention = hasMoreAttention
        if historyNeedsRefresh && !self.historyNeedsRefresh && !verifyingOutput { resetLocationCheck() }
        self.historyNeedsRefresh = historyNeedsRefresh
        self.acknowledged = acknowledged
        if let pinned = acknowledgedSelection, !isAcknowledged(pinned) { acknowledgedSelection = nil }
        self.refusedEntries = refusedEntries
        if !hasChosenInitialFilter, !records.isEmpty || !attentionRecords.isEmpty || unfinishedCount > 0 || !refusedEntries.isEmpty {
            let section: Filter
            if !attentionRecords.isEmpty || records.contains(where: { includes($0, in: .attention) })
                || unfinishedCount > 0 || !refusedEntries.isEmpty { section = .attention }
            else { section = records.contains(where: Self.permitsUndo) ? .undo : .history }
            filter.selectedSegment = section.rawValue
            hasChosenInitialFilter = true
        }
        if let requestedRecordID, let record = knownRecord(requestedRecordID) {
            showRequestedRecord(record)
        }
        applyFilter(preserving: selectedID)
        if requestedRecordID != nil { selectRequestedRecord() }
        summary.stringValue = "\(records.count) recorded operation\(records.count == 1 ? "" : "s") loaded"
            + (hasMore ? " · earlier operations available" : "")
            + (unfinishedCount > 0 ? " · \(unfinishedCount) require review" : "")
            + (refusedEntries.isEmpty ? "" : " · \(refusedEntries.count) unreadable or unrecognized record\(refusedEntries.count == 1 ? " was" : "s were") preserved")
        if historyNeedsRefresh, let historyMessage { summary.stringValue = historyMessage }
        else if let trashRestoreCheck, selected == nil || selected?.id == trashRestoreCheck.id {
            summary.stringValue = trashRestoreCheck.message
        } else if let historyMessage { summary.stringValue = historyMessage }
        prepareHistoryButton.isHidden = !canPrepareHistory
        updateSelection()
    }

    @objc private func prepareHistory(_ sender: Any?) { onPrepareHistory() }
    @objc private func showRecordedPaths(_ sender: Any?) {
        guard !isClosed, !historyNeedsRefresh, !recordedPaths.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(Array(recordedPaths.prefix(16)))
    }
    @objc private func showLocations(_ sender: Any?) {
        guard !isClosed else { return }
        guard let request = selectedLocationCheck else { showRecordedPaths(sender); return }
        guard !historyNeedsRefresh, locationCheckTask == nil, canDeliverFoundItems,
              let selected, request == locationCheckSelection, let checkedLocations, !checkedLocations.foundItemURLs.isEmpty,
              let onCheckLocations else { return }
        revealingItems = true
        locationCheckGeneration = UUID()
        let generation = locationCheckGeneration
        locationCheckTask = Task { [weak self] in
            let fresh = try? await onCheckLocations(selected)
            guard let self, !Task.isCancelled, !isClosed, !historyNeedsRefresh, locationCheckGeneration == generation,
                  selectedLocationCheck == request else { return }
            locationCheckTask = nil; revealingItems = false
            self.checkedLocations = fresh
            locationCheckFailed = fresh == nil
            updateSelection()
            guard canDeliverFoundItems, let fresh, fresh == checkedLocations else { return }
            #if DEBUG
            if let revealFoundItemsForVerification { revealFoundItemsForVerification(fresh.foundItemURLs); return }
            #endif
            NSWorkspace.shared.activateFileViewerSelecting(fresh.foundItemURLs)
        }
        updateSelection()
    }

    private var canDeliverFoundItems: Bool {
        guard let window, window.attachedSheet == nil else { return false }
        #if DEBUG
        if revealFoundItemsForVerification != nil { return true }
        #endif
        return window.isKeyWindow
    }
    @objc private func checkLocations(_ sender: Any?) {
        guard !isClosed, !historyNeedsRefresh, locationCheckTask == nil, let selected, let request = selected.locationCheck,
              let onCheckLocations else { return }
        locationCheckSelection = request; checkedLocations = nil; locationCheckFailed = false
        outputVerificationNote = nil
        locationCheckTask = Task { [weak self] in
            let report = try? await onCheckLocations(selected)
            guard let self, !Task.isCancelled, !self.isClosed, self.selectedLocationCheck == request else { return }
            self.locationCheckTask = nil
            self.checkedLocations = report
            self.locationCheckFailed = report == nil
            self.updateSelection()
        }
        updateSelection()
    }

    @objc private func verifyOutput(_ sender: Any?) {
        if verifyingOutput { locationCheckTask?.cancel(); return }
        guard !isClosed, !historyNeedsRefresh, locationCheckTask == nil, let verification = checkedLocations?.verification,
              let selected, let request = selected.locationCheck, locationCheckSelection == request,
              let onVerifyOutcome else { return }
        verifyingOutput = true; outputVerificationNote = nil
        locationCheckGeneration = UUID()
        let generation = locationCheckGeneration
        locationCheckTask = Task { [weak self] in
            let note: String
            do {
                try await onVerifyOutcome(selected, verification)
                note = switch verification {
                case .keepNewName: "The new name was verified. Undo is available in Operation Recovery."
                case .keepOriginalName: "The original name was verified. The item stayed in place."
                case .publishedOutput: "The output was verified. Undo is available in Operation Recovery."
                case .finishSaving: "Saved to the recorded location. Undo is available in Operation Recovery."
                }
            } catch is CancellationError {
                note = verification == .finishSaving ? "Saving stopped. Check Locations to inspect the staged item." : "Verification stopped."
            } catch FileOperationFailure.sourceChanged {
                note = "The item or its recorded proof changed. Check its locations again."
            } catch FileOperationFailure.destinationChanged {
                note = "The destination folder changed. Check Locations again."
            } catch FileOperationFailure.conflict where verification == .keepNewName {
                note = "The original name is now in use. Check Locations again."
            } catch FileOperationFailure.conflict where verification == .keepOriginalName {
                note = "The new name is now in use. Check Locations again."
            } catch FileOperationFailure.conflict where verification == .finishSaving {
                note = "The destination name is now in use. Check Locations again."
            } catch FileOperationFailure.recoveryUncertain where verification == .finishSaving {
                note = "The save couldn’t be confirmed. Check Locations before acting again."
            } catch {
                note = verification == .finishSaving ? "The item couldn’t be saved. Check folder access and refresh the operation."
                    : "Verification couldn’t finish. Check folder access and refresh the operation."
            }
            guard let self, !self.isClosed, self.selectedLocationCheck == request,
                  self.locationCheckGeneration == generation else { return }
            self.locationCheckTask = nil; self.verifyingOutput = false
            self.checkedLocations = nil; self.outputVerificationNote = note
            self.updateSelection()
        }
        updateSelection()
    }
    #if DEBUG
    var offersHistoryPreparationForVerification: Bool { !prepareHistoryButton.isHidden }
    func selectKnownRecordForVerification(_ id: UUID) {
        requestSelection(recordID: id)
        guard knownRecord(id) != nil else { return }
        requestedRecordMessage = nil
        selectRequestedRecord()
    }
    func showStorageDetailsForVerification(_ visible: Bool) {
        if visible == advanced.isHidden { detailsToggle.performClick(nil) }
    }
    #endif

    func numberOfRows(in tableView: NSTableView) -> Int { records.count }
    func updateRetention(records: [RecoveryRetentionRecord], checking id: UUID? = nil) {
        retention = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        storageCheck = id.map { ($0, .checking) }
        updateSelection()
    }
    func showStorageCheckUnavailable(for id: UUID) {
        guard selectedStorageRecordID == id else { return }
        retention[id] = nil
        storageCheck = (id, .unavailable)
        updateSelection()
    }
    func finishStorageCheck(for id: UUID) {
        guard storageCheck?.id == id, storageCheck?.state == .checking else { return }
        storageCheck = nil
        updateSelection()
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let record = records[row]
        switch tableColumn?.identifier.rawValue {
        case "when": return label(record.createdAt.formatted(date: .abbreviated, time: .shortened), size: 12)
        case "operation": return label(record.kind == .selectionGroup ? "Organize Selection" : record.operation)
        default: return label(isAcknowledged(record) ? "Reminder dismissed · kept in History" : Self.statusText(record))
        }
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdatingSelection else { return }
        if let selected, selected.id != requestedRecordID {
            requestedRecordID = nil; requestedRecordMessage = nil
        }
        updateSelection()
        if let selectedStorageRecordID {
            ToolContentMotion.reveal(detail)
            onInspectRetention(selectedStorageRecordID)
        }
    }
    private func updateSelection() {
        let focus = window?.firstResponder
        if locationCheckSelection != selectedLocationCheck { resetLocationCheck() }
        checkLocationsButton.isHidden = selectedLocationCheck == nil || onCheckLocations == nil
        checkLocationsButton.isEnabled = !historyNeedsRefresh && locationCheckTask == nil
        let verification = checkedLocations?.verification
        verifyOutputButton.isHidden = onVerifyOutcome == nil || verification == nil
        verifyOutputButton.title = if verifyingOutput { verification == .finishSaving ? "Stop Saving" : "Stop Verification" }
            else if verification == .keepNewName { "Keep New Name" }
            else if verification == .keepOriginalName { "Keep Original Name" }
            else if verification == .finishSaving { "Finish Saving" }
            else { "Verify Output" }
        verifyOutputButton.toolTip = verification == .finishSaving ? "Save the checked staged item at the recorded destination." : nil
        verifyOutputButton.isEnabled = verifyingOutput || !historyNeedsRefresh && locationCheckTask == nil
        logsButton.isEnabled = selected != nil && onShowLogs != nil
        let selectedIsAcknowledged = selected.map(isAcknowledged) == true
        let selection = selectedRecords
        let selectedReminders = selection.filter { $0.acknowledgement != nil && !isAcknowledged($0) }
        acknowledgeButton.isHidden = onSetAcknowledged == nil || (selectedReminders.isEmpty && !selectedIsAcknowledged)
        acknowledgeButton.isEnabled = !historyNeedsRefresh && reminderTask == nil
        acknowledgeButton.title = if selectedIsAcknowledged { "Return to Needs Attention" }
            else if selection.count > 1 { "Dismiss \(selectedReminders.count) Reminders" }
            else { "Dismiss Reminder" }
        acknowledgeButton.toolTip = selectedIsAcknowledged
            ? "Show this review in Needs Attention again."
            : "Keep selected operations in History. If an operation changes, it can appear in Needs Attention again."
        let allowsAll = searchTerm.isEmpty && onDismissAllReminders != nil
        dismissAllButton.title = allowsAll || searchTerm.isEmpty && !hasMoreAttention ? "Dismiss All Reminders" : "Dismiss Shown Reminders"
        dismissAllButton.toolTip = "Keep operations and their recorded files in History. Dismiss the current reminders."
        let hasDisplayedReminders = records.contains { $0.acknowledgement != nil && !isAcknowledged($0) }
        dismissAllButton.isHidden = selectedFilter != .attention || (onSetAcknowledged == nil && !allowsAll)
            || (!hasDisplayedReminders && !(allowsAll && hasMoreAttention))
        dismissAllButton.isEnabled = acknowledgeButton.isEnabled && searchTask == nil
        listActions.isHidden = dismissAllButton.isHidden && loadMoreButton.isHidden
        if (focus === dismissAllButton && dismissAllButton.isHidden)
            || (focus === acknowledgeButton && acknowledgeButton.isHidden)
            || (focus === loadMoreButton && loadMoreButton.isHidden) {
            window?.makeFirstResponder(table)
        }
        logsButton.isHidden = !logsButton.isEnabled
        let checksLocations = selectedLocationCheck != nil && onCheckLocations != nil
        locationsButton.title = if checksLocations {
            (checkedLocations?.foundItemURLs.count ?? 0) > 1 ? "Reveal Items in Finder" : "Reveal Item in Finder"
        } else { "Show Recorded Paths in Finder" }
        locationsButton.isHidden = checksLocations ? checkedLocations?.foundItemURLs.isEmpty != false : recordedPaths.isEmpty
        locationsButton.isEnabled = !historyNeedsRefresh && (!checksLocations || locationCheckTask == nil)
        recordedPathsButton.isHidden = !checksLocations || recordedPaths.isEmpty
        recordedPathsButton.isEnabled = !historyNeedsRefresh
        let heldTrash = selected.map(Self.holdsOrdinaryTrash) == true
        undoButton.isEnabled = !historyNeedsRefresh && selected?.canUndo == true && !heldTrash
        let canRestoreZIP = selected?.canRestoreOriginalArchive == true
        recoverButton.isEnabled = !historyNeedsRefresh && (selected?.canRecover == true || canRestoreZIP) && !heldTrash
        recoverButton.title = canRestoreZIP ? "Restore Original " + (selected?.originalArchiveFormatName ?? "Archive") : "Restore Original State"
        let grouped = selected?.kind == .groupedCopy
        let selectionGroup = selected?.kind == .selectionGroup
        let textRevision = selected?.kind == .textRevision
        let checkingTrashRestore = selected?.selectedTrashRestoreNeedsCheck == true && onCheckTrashRestore != nil && !heldTrash
        undoButton.isHidden = textRevision || selected?.canUndo != true
        recoverButton.isHidden = grouped || selectionGroup || textRevision || (selected?.canRecover != true && !canRestoreZIP)
        reviewCopiesButton.isHidden = !grouped && !selectionGroup && !textRevision && !checkingTrashRestore
        reviewCopiesButton.title = if checkingTrashRestore { "Check Restore Outcome" }
            else if textRevision { "Review Saved Versions…" }
            else if selectionGroup { "Review Grouping…" }
            else { "Review Copied Files…" }
        reviewCopiesButton.isEnabled = !historyNeedsRefresh && (grouped || (selectionGroup && onReviewGrouping != nil)
            || (textRevision && onReviewTextVersions != nil) || checkingTrashRestore)
        undoButton.title = selectionGroup ? "Undo Grouping" : "Undo Selected"
        let storageID = selectedStorageRecordID
        if storageCheck?.id != storageID { storageCheck = nil }
        let storage = storageID.flatMap { retention[$0] }
        let checkState = storageCheck?.state
        let showsStorage = storageID != nil && selected?.selectedTrashRestoreNeedsCheck != true
        let checkUnavailable = checkState == .unavailable
        storageStatus.stringValue = switch (showsStorage, checkState) {
        case (true, .some(.checking)): "Checking this operation’s recovery storage…"
        case (true, .some(.unavailable)): "Recovery storage couldn’t be checked. If the original drive is disconnected, reconnect it and check again."
        case (true, nil) where storage?.areas.isEmpty == true: storage?.protectionReason ?? "This operation has no retained storage."
        default: ""
        }
        storageStatus.isHidden = storageStatus.stringValue.isEmpty
        checkStorageButton.title = checkUnavailable ? "Check Storage Again" : "Check Recovery Storage"
        checkStorageButton.isHidden = !showsStorage || checkState == .checking || storage != nil && !checkUnavailable
        checkStorageButton.isEnabled = !historyNeedsRefresh
        cleanupButton.title = if selectionGroup { "Clean Up Temporary Folders…" }
            else if storage?.holdsOnlyEmptyStaging == true { "Move Empty Staging to Trash…" }
            else { "Move Recovery Copies to Trash…" }
        let hasCleanup = !textRevision && storage?.canCleanup == true
        cleanupButton.isEnabled = !historyNeedsRefresh && hasCleanup && OrdinaryNativeTrashFeature.available
        cleanupButton.isHidden = !hasCleanup
        undoButton.toolTip = heldTrash ? OrdinaryNativeTrashFeature.recoveryHoldMessage : nil
        recoverButton.toolTip = heldTrash ? OrdinaryNativeTrashFeature.recoveryHoldMessage : nil
        cleanupButton.toolTip = !OrdinaryNativeTrashFeature.available ? OrdinaryNativeTrashFeature.retirementHoldMessage : nil
        if let selected {
            selectionHeading.stringValue = selected.kind == .selectionGroup ? "Organize Selection" : selected.operation
            selectionExplanation.stringValue = Self.explanation(selected)
            if let checkedLocations {
                selectionExplanation.stringValue += "\n\n" + Self.locationFinding(checkedLocations.from, role: "Previous location")
                    + "\n" + Self.locationFinding(checkedLocations.to, role: "New location")
            } else if locationCheckTask != nil { selectionExplanation.stringValue += "\n\nChecking recorded locations…" }
            else if locationCheckFailed { selectionExplanation.stringValue += "\n\nThese locations couldn’t be checked. Refresh the operation and check again." }
            if verifyingOutput { selectionExplanation.stringValue += "\n\nVerifying the published output…" }
            else if let outputVerificationNote { selectionExplanation.stringValue += "\n\n" + outputVerificationNote }
            detail.string = "\(selectionGroup ? "Organize Selection" : selected.operation)\n\(Self.statusText(selected))\n\n"
                + selected.locations.prefix(32).map(\.path).joined(separator: "\n")
                + "\n\nRecovery rechecks the recorded items. Changed, missing or ambiguous locations are preserved for review."
            if let checkedLocations {
                detail.string += "\n\nLocation check · file identity and metadata"
                    + "\nPrevious location\n" + checkedLocations.from.url.path
                    + "\nNew location\n" + checkedLocations.to.url.path
            }
            if selectedIsAcknowledged { detail.string += "\n\nReminder dismissed for this version of the operation. You can return it to Needs Attention." }
            if selected.requiresManualTrashReview {
                detail.string += "\n\nThis Trash attempt has no verified result. The original may remain in place or may have moved. Listed paths are clues about where to look. Use Show Recorded Paths in Finder to inspect them and verify the item before acting. The record remains in review."
            }
            if heldTrash { detail.string += "\n\n" + OrdinaryNativeTrashFeature.recoveryHoldMessage }
            if selected.nativeTrashMarkChanged {
                detail.string += "\n\nmacOS updated security information during the move. Traverse checks that this is the same file before restoring it."
            }
            if hasCleanup && !OrdinaryNativeTrashFeature.available {
                detail.string += "\n\n" + OrdinaryNativeTrashFeature.retirementHoldMessage
            }
            if selected.zipReplacementNotStarted {
                detail.string += "\n\nPreparation ended before Traverse renamed the original or published a replacement. Any preparation files remain protected."
            }
            if let backups = retention[selected.id], !backups.areas.isEmpty {
                if selectionGroup {
                    detail.string += "\n\nTemporary folders support Undo for this grouping. Cleanup checks these folders and keeps your organized files."
                } else if backups.holdsOnlyEmptyStaging {
                    detail.string += "\n\nThis operation retains only empty staging folders."
                    if selected.canUndo { detail.string += " These folders support Undo." }
                } else {
                    detail.string += "\n\nRecovery storage · " + (backups.logicalBytes.map(FileSizeText.string) ?? "Size not fully available")
                }
                if let reason = backups.protectionReason { detail.string += "\n" + reason }
                detail.string += "\n" + backups.areas.prefix(16).map { area in
                    area.url.path + (area.verified ? " · verified" : " · protected")
                }.joined(separator: "\n")
            }
        } else if selection.count > 1 {
            selectionHeading.stringValue = "\(selection.count) operations selected"
            selectionExplanation.stringValue = selectedReminders.isEmpty
                ? "Select one operation to see its available actions."
                : "Dismiss the selected reminders, or select one operation to see its other actions."
            detail.string = "Select one operation to inspect its recorded locations."
        } else {
            let empty: (title: String, message: String)
            if !searchTerm.isEmpty {
                empty = searchTask != nil ? ("Searching loaded operations…", "")
                    : ("No loaded operations match", loadMoreButton.isHidden ? "Try a different name, location or operation."
                        : "Load earlier operations or try a different search.")
            } else if !refusedEntries.isEmpty && selectedFilter == .attention {
                empty = ("Some history needs inspection", "Use Show Recorded Paths in Finder to inspect the unreadable records.")
            } else if requestedRecordID != nil || !records.isEmpty {
                empty = ("Select an operation", "Choose an operation to see its result and available actions.")
            } else {
                empty = switch selectedFilter {
                case .attention: (hasMoreAttention || historyNeedsRefresh ? "No loaded operations need attention" : "No operations need attention",
                                  "Verified operations settle automatically in the background and remain recorded in History and App Logs. Use Undo for reversible changes.")
                case .undo: ("No loaded operations can be undone", "Use History to see other recorded results.")
                case .history: ("No recorded operations", "Results appear here after you run a file operation.")
                }
            }
            selectionHeading.stringValue = empty.title
            selectionExplanation.stringValue = requestedRecordMessage ?? empty.message
            detail.string = requestedRecordMessage ?? "Select an operation to inspect its locations and available actions."
        }
        if reminderTask != nil { selectionExplanation.stringValue += "\n\nChecking reminders…" }
        else if let reminderNotice { selectionExplanation.stringValue += "\n\n" + reminderNotice }
        if !refusedEntries.isEmpty {
            detail.string += "\n\nUnreadable or unrecognized records preserved for inspection:\n"
                + refusedEntries.prefix(32).map(\.path).joined(separator: "\n")
                + (refusedEntries.count > 32 ? "\nShowing the first 32 of \(refusedEntries.count) preserved paths." : "")
        }
        onSelectedRecordChange?(selected?.id)
    }
    private static func locationFinding(_ location: OperationRecoveryLocationReport.Location, role: String) -> String {
        let description = switch location.status {
        case .recordedItem: "Recorded item found"
        case .recordedItemWithChangedMetadata: "Recorded item found with changed metadata"
        case .recordedItemAtAnotherSpelling: "Recorded item found under another spelling"
        case .differentItem: "Occupied by a different item"
        case .vacant: "Empty"
        case .unavailable: "Unavailable to check"
        }
        let label = location.isRecoveryStorage ? "\(role) (recovery storage)" : role
        return "\(label) · \(description)"
    }
    private static func statusText(_ record: OperationRecoveryRecord) -> String {
        if record.requiresManualTrashReview { return "Trash result uncertain · inspect locations" }
        if record.selectedTrashRestoreNeedsCheck { return "Trash restore needs checking" }
        if record.zipReplacementNotStarted { return "Stopped before archive replacement" }
        if record.transferPreparationInterrupted { return "Interrupted before transferring any files" }
        if record.stagedCopyInterruptedBeforePublication { return "Copy interrupted before publishing" }
        if record.transferStoppedBeforePublication {
            return record.canUndo ? "Stopped · Undo available for completed items" : "Stopped before publishing"
        }
        if record.transferRefusedBeforePublication {
            return record.canUndo ? "Transfer refused · Undo available" : "Transfer refused before publishing"
        }
        if record.creationRefusedBeforePublication { return "Destination conflict · no output published" }
        if record.creationStoppedBeforePublication { return "Stopped before publishing" }
        if record.creationInputsChangedBeforePublication { return "Selection or location changed · no output published" }
        if record.renameRefusedBeforePublication { return "Name already taken · no changes made" }
        if record.renameStoppedBeforePublication { return "Stopped · original name kept" }
        if record.renamePreparationInterrupted { return "Rename interrupted before submitting" }
        if record.renameOriginalNameVerified { return "Original name verified" }
        if holdsOrdinaryTrash(record) { return "Trash history · restore in Finder" }
        if record.canRestoreOriginalArchive { return record.originalArchiveFormatName + " update interrupted" }
        if record.canRecover { return "Review interrupted operation" }
        if record.canUndo {
            return record.state == "committed"
                ? "Completed · Undo available" : "Recorded changes · Undo available"
        }
        switch record.state {
        case "committed": return "Completed"
        case "needsReview", "cleanupReview": return "Review required · inspect retained locations"
        case "trashDeleteReview": return "Permanent deletion needs review"
        case "trashDeleted": return "Trash items permanently deleted"
        case "cleaned": return "Backups moved to Trash · Undo ended"
        default: return record.state.replacingOccurrences(of: "-", with: " ").capitalized
        }
    }
    private static func explanation(_ record: OperationRecoveryRecord) -> String {
        if record.requiresManualTrashReview {
            return "Traverse couldn’t verify where this item ended up. Inspect the recorded locations before making further changes. This earlier result can’t be undone automatically."
        }
        if record.selectedTrashRestoreNeedsCheck {
            return "Traverse couldn’t confirm the selected item’s restore. Check Restore Outcome verifies its recorded locations without moving any files."
        }
        if holdsOrdinaryTrash(record) { return OrdinaryNativeTrashFeature.recoveryHoldMessage }
        if record.zipReplacementNotStarted {
            if record.state == "committed" {
                return "Traverse stopped while preparing this archive. The original was left in place. Run the update again when ready."
            }
            return "Traverse stopped while preparing this archive. Inspect the recorded locations before making further changes."
        }
        if record.stagedCopyInterruptedBeforePublication {
            return "Traverse recorded a verified private stage. Start Copy again if needed, or use Storage Details to check the staged file."
        }
        if record.renamePreparationInterrupted {
            return "The requested name was recorded before the rename started. Use Check Locations to inspect the current name."
        }
        if record.transferRefusedBeforePublication {
            return record.canUndo
                ? "Traverse couldn’t publish one or more items. It continued with independent items. Undo can reverse the changes that finished."
                : "Traverse couldn’t publish this transfer. Check the source, destination and available space before trying again."
        }
        if record.transferStoppedBeforePublication {
            return record.canUndo
                ? "Traverse stopped before publishing the remaining items. You can Undo the changes that finished."
                : "The destination received no output from this transfer. Storage Details shows any retained staging."
        }
        if record.creationRefusedBeforePublication {
            return "Traverse kept the existing item in place. Choose a different name when you try again."
        }
        if record.creationStoppedBeforePublication {
            return "Traverse stopped while the result was still in private staging. You can start this operation again."
        }
        if record.creationInputsChangedBeforePublication {
            return "The source or destination changed before the result was published. Review the current files and destination before starting again."
        }
        if record.renameRefusedBeforePublication {
            return "Both items stayed in place. Choose a different name to rename the original."
        }
        if record.renameStoppedBeforePublication {
            return "Traverse stopped before renaming the item. The original name is still present."
        }
        if record.renameOriginalNameVerified {
            return "Traverse verified the recorded item at its original name and closed this review. The item stayed in place."
        }
        if record.canRestoreOriginalArchive {
            return "The archive update stopped before the edited archive was put in place. Restore Original Archive checks the retained original before returning it to its previous location. If the files changed, they stay in place for review."
        }
        if record.kind == .textRevision { return "Review the retained text versions before choosing what to keep or export." }
        if record.state == "trashDeleteReview" {
            return "Permanent deletion could not confirm every item. This group cannot be restored as a whole. Review its recorded item outcomes and locations before making further changes."
        }
        if record.state == "trashDeleted" { return "This group’s Trash copies were permanently deleted. Restore is no longer available." }
        if record.canRecover {
            return record.locationCheck == nil
                ? "This operation was interrupted. Restore Original State checks the recorded changes and keeps existing occupants."
                : "Check Locations shows where the recorded item is now. Restore Original State checks the changes and keeps existing occupants."
        }
        if record.kind == .groupedCopy { return "Review the completed copies and any items that still need attention. The originals remain at their source." }
        if record.locationCheck != nil {
            return "This operation was interrupted. Check Locations shows whether the recorded item is still in staging or at its destination. It leaves both locations as they are."
        }
        if record.canUndo { return "The operation finished. Undo checks the recorded items before reversing its changes." }
        if record.requiresReviewAttention {
            return record.locations.isEmpty
                ? "This operation ended before Traverse could confirm an outcome. Open the operation log for details."
                : "Some changes couldn’t be confirmed. Inspect the recorded locations before making further changes."
        }
        if record.state == "cleaned" { return "Recovery copies were moved to Trash. Undo is no longer available for this operation." }
        return "This operation has no available Undo or restoration action. Its recorded details remain available below."
    }
    @objc private func undoSelected(_ sender: Any?) {
        guard !historyNeedsRefresh, let selected, selected.canUndo, !Self.holdsOrdinaryTrash(selected) else { return }
        onUndo(selected)
    }
    @objc private func checkSelectedStorage(_ sender: Any?) {
        guard checkStorageButton.isEnabled, !checkStorageButton.isHidden, let selectedStorageRecordID else { return }
        onInspectRetention(selectedStorageRecordID)
    }
    @objc private func showSelectedLogs(_ sender: Any?) {
        guard let selected else { return }
        onShowLogs?(selected)
    }
    @objc private func toggleAcknowledgement(_ sender: Any?) {
        if let selected, isAcknowledged(selected) { changeReminders([selected], acknowledging: false) }
        else { changeReminders(selectedRecords.filter { $0.acknowledgement != nil && !isAcknowledged($0) }, acknowledging: true) }
    }
    @objc private func dismissShownReminders(_ sender: Any?) {
        guard selectedFilter == .attention, searchTask == nil else { return }
        if searchTerm.isEmpty, let onDismissAllReminders {
            changeReminders([], acknowledging: true, staysInAttention: true, action: onDismissAllReminders)
        } else {
            changeReminders(records.filter { $0.acknowledgement != nil && !isAcknowledged($0) }, acknowledging: true, staysInAttention: true)
        }
    }
    private func changeReminders(_ candidates: [OperationRecoveryRecord], acknowledging: Bool, staysInAttention: Bool = false,
                                 action: (() async throws -> Set<OperationReviewAcknowledgement>)? = nil) {
        guard !historyNeedsRefresh, reminderTask == nil else { return }
        let submit: () async throws -> Set<OperationReviewAcknowledgement>
        if let action { submit = action }
        else {
            guard !candidates.isEmpty, let onSetAcknowledged else { return }
            submit = { try await onSetAcknowledged(candidates, acknowledging) }
        }
        guard candidates.count <= OperationReviewAcknowledgement.limit else {
            reminderNotice = "Select a smaller group of reminders to dismiss."
            updateSelection()
            return
        }
        reminderNotice = nil
        reminderTask = Task { [weak self] in
            do {
                let updated = try await submit()
                guard let self, !Task.isCancelled, !self.isClosed else { return }
                self.reminderTask = nil
                if acknowledging {
                    self.acknowledged.formUnion(updated)
                    if updated.count == 1 && candidates.count == 1 && !staysInAttention && self.selectedFilter == .attention {
                        self.acknowledgedSelection = candidates.first
                        self.filter.selectedSegment = Filter.history.rawValue
                    }
                } else { self.acknowledged.subtract(updated) }
                self.reminderNotice = if !acknowledging { "Reminder returned to Needs Attention." }
                    else if updated.isEmpty { "No additional reminders could be dismissed." }
                    else if updated.count == 1 { "Reminder dismissed. The operation is in History." }
                    else { "Dismissed \(updated.count) reminders. The operations are in History." }
                if updated.count < candidates.count { self.reminderNotice? += " Other selected operations changed. Review their latest results." }
                self.applyFilter(preserving: candidates.count == 1 ? candidates.first?.id : nil)
            } catch {
                guard let self, !Task.isCancelled, !self.isClosed else { return }
                self.reminderTask = nil
                self.reminderNotice = error as? ReminderFailure == .capacity
                    ? "There are too many reminders to dismiss together. Select a smaller group or return dismissed items from History."
                    : "The reminders could not be checked. Refresh and try again."
                self.updateSelection()
            }
        }
        updateSelection()
    }
    @objc private func reviewCopiedFiles(_ sender: Any?) {
        guard !historyNeedsRefresh, let selected else { return }
        if selected.kind == .selectionGroup { onReviewGrouping?(selected) }
        else if selected.kind == .groupedCopy { onReviewCopiedFiles(selected) }
        else if selected.kind == .textRevision { onReviewTextVersions?(selected) }
        else if selected.selectedTrashRestoreNeedsCheck && !Self.holdsOrdinaryTrash(selected) { onCheckTrashRestore?(selected) }
    }
    #if DEBUG
    var verificationCanReviewCopiedFiles: Bool { !reviewCopiesButton.isHidden && reviewCopiesButton.isEnabled }
    func verificationReviewCopiedFiles() { reviewCopiesButton.performClick(nil) }
    #endif
    @objc private func cleanupSelected(_ sender: Any?) {
        guard !historyNeedsRefresh, OrdinaryNativeTrashFeature.available,
              let record = selectedStorageRecordID.flatMap({ retention[$0] }), record.canCleanup else { return }
        onCleanup(record)
    }
    @objc private func loadMore(_ sender: Any?) { if !historyNeedsRefresh { onLoadMore() } }
    @objc private func recoverSelected(_ sender: Any?) {
        guard !historyNeedsRefresh, let selected, selected.canRecover || selected.canRestoreOriginalArchive,
              !Self.holdsOrdinaryTrash(selected) else { return }
        let alert = NSAlert()
        let restoringZIP = selected.canRestoreOriginalArchive
        alert.messageText = restoringZIP ? "Restore the original " + selected.originalArchiveFormatName + "?" : "Restore the original state of this interrupted operation?"
        alert.informativeText = restoringZIP
            ? "Traverse checks the retained original before returning it to its previous location. Any file already there will be kept. The edited preparation copy stays available for review."
            : "Only recorded changes that can still be verified will be reversed. Existing occupants will be kept. Uncertain locations will remain for review."
        alert.addButton(withTitle: restoringZIP ? "Restore Original " + selected.originalArchiveFormatName : "Restore Original State")
        alert.addButton(withTitle: "Cancel")
        guard let window else { return }
        alert.beginSheetModal(for: window) { [weak self] result in
            guard result == .alertFirstButtonReturn, let self, !historyNeedsRefresh,
                  self.selected?.id == selected.id else { return }
            onRecover(selected)
        }
    }
}
