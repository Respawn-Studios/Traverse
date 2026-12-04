import AppKit
@_spi(ApplicationOwnership) import LocalStorage
import SwiftUI

@MainActor
private final class OwnedTrashItemsTable: NSTableView, FileColumnSizingTable {
    let columnSizing = FileColumnSizing()
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        headerView = ColumnSizingHeaderView(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }
    override func layout() { super.layout(); columnSizing.fit(self) }
}

/// The list reads recorded metadata only. All Restore/Delete authority belongs
/// to the existing browser operation owner and the FileOperations engine.
@MainActor
final class OwnedTrashWindow: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    struct HomeRevealContext: Equatable, Sendable {
        let presentation: UUID
        let focus: UUID
    }
    enum HomeItemAction { case reveal, findRecordedItem }
    enum RecordedLocation { case originalFolder, trashedItem }

    private let groupsTable = NSTableView()
    private let itemsTable = OwnedTrashItemsTable()
    private let split = NSSplitViewController()
    private let detailHost = NSView()
    private let selectedHeading = label("Select a group", size: 19, weight: .semibold)
    private let date = label("", size: 12, color: .secondaryLabelColor)
    private let explanation = NSTextField(wrappingLabelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let footer = label("", size: 12, color: .secondaryLabelColor)
    private let scope = NSTextField(wrappingLabelWithString: "Items moved to Trash using Traverse.")
    private let sectionPicker = NSSegmentedControl(labels: ["Moved with Traverse", "Home Trash"],
        trackingMode: .selectOne, target: nil, action: nil)
    private let homeFilter = NSSearchField()
    private let groupFilter = NSSearchField()
    private let homeContent = InterfaceHostingView<AnyView>(content: AnyView(EmptyView()))
    private var recordedContent: NSStackView?
    private var homeContents: NativeTrashContents?
    private var homeListingMessage = ""
    private var homeRowsAreCurrent = false
    private var offersHomeAccessReview = false
    private var homeStatusDetail: String?
    private var homeRevealNotice: String?
    private var homePresentation = UUID()
    private var homeFocus = UUID()
    private var homeBusy = false
    private let spinner = NSProgressIndicator()
    private let restore = NSButton(title: "Restore Items", target: nil, action: nil)
    private let restoreItem = NSButton(title: "Restore Selected", target: nil, action: nil)
    private let checkRestore = NSButton(title: "Check Restore Outcome", target: nil, action: nil)
    private let remove = NSButton(title: "Permanently Delete…", target: nil, action: nil)
    private let refresh = NSButton(title: "Refresh", target: nil, action: nil)
    private let openHomeTrash = NSButton(title: "Home Trash in Finder", target: nil, action: nil)
    private let loadMore = NSButton(title: "Load Earlier Items", target: nil, action: nil)
    private let review = NSButton(title: "Review Operation…", target: nil, action: nil)
    private let originalFolder = NSButton(title: "Open Original Folder", target: nil, action: nil)
    private let revealTrashedItem = NSButton(title: "Show in Finder", target: nil, action: nil)
    private let restoreAs = NSButton(title: "Restore As…", target: nil, action: nil)
    private var groups: [OwnedTrashGroupPresentation] = []
    private var displayedGroups: [OwnedTrashGroupPresentation] = []
    private var emptyTitle = "No recorded Trash items"
    private var offersHistoryReview = false
    private var wasPresented = false
    private var wasSizedSidebar = false
    private var selectionLocked = false
    private var isUpdating = false
    private var checksRecordedLocation = false
    private(set) var originalFolderSelectionRevision = UUID()
    private(set) var isBusy = false
    private(set) var isOpen = false
    private(set) var isShowingHome = false
    var onRefresh: (() -> Void)?
    var onOpenHomeTrash: (() -> Bool)?
    var onReviewHomeAccess: (() -> Bool)?
    var onHomeItemAction: ((NativeTrashContents.Item, HomeRevealContext, HomeItemAction) -> Void)?
    var onHomeSectionChanged: ((Bool) -> Void)?
    var onHomeActivated: (() -> Void)?
    var onLoadMore: (() -> Void)?
    var onRestore: ((UUID, Int?) -> Void)?
    var onRestoreAs: ((UUID, Int) -> Void)?
    var onCheckRestore: ((UUID) -> Void)?
    var onDelete: ((UUID) -> Void)?
    var onReview: ((UUID?) -> Void)?
    var onOpenOriginalFolder: ((UUID, Int) -> Void)?
    var onRevealTrashedItem: ((UUID, Int) -> Void)?
    var onClose: (() -> Void)?

    var selectedGroupID: UUID? { selectedGroup?.id }
    private var selectedGroup: OwnedTrashGroupPresentation? {
        displayedGroups.indices.contains(groupsTable.selectedRow) ? displayedGroups[groupsTable.selectedRow] : nil
    }
    private var selectedItem: OwnedTrashItemPresentation? {
        guard let group = selectedGroup, group.entries.indices.contains(itemsTable.selectedRow) else { return nil }
        return group.entries[itemsTable.selectedRow]
    }
    private var itemForOriginalFolder: OwnedTrashItemPresentation? {
        guard let group = selectedGroup, group.canOpenOriginalFolder else { return nil }
        return selectedItem ?? (group.entries.count == 1 ? group.entries.first : nil)
    }
    private var itemForRestoreAs: OwnedTrashItemPresentation? {
        guard let group = selectedGroup, group.canRestoreSelected else { return nil }
        let item = selectedItem ?? (group.retainedCount == 1 ? group.entries.first(where: \.isRetained) : nil)
        return item?.isRetained == true ? item : nil
    }
    private var itemForTrashReveal: OwnedTrashItemPresentation? {
        guard let item = itemForOriginalFolder, item.isRetained else { return nil }
        return item
    }

    func acceptsRecordedLocation(group id: UUID, entryID: Int, revision: UUID, location: RecordedLocation) -> Bool {
        let item = location == .originalFolder ? itemForOriginalFolder : itemForTrashReveal
        return isOpen && !isShowingHome && !isBusy && window?.isKeyWindow == true && window?.attachedSheet == nil
            && originalFolderSelectionRevision == revision && selectedGroupID == id && item?.id == entryID
    }
    func stillShowsRestoreSelection(group id: UUID, entryID: Int, revision: UUID) -> Bool {
        isOpen && !isShowingHome && originalFolderSelectionRevision == revision
            && selectedGroupID == id && itemForRestoreAs?.id == entryID
    }
    func showRecordedLocationCheck(_ checking: Bool, location: RecordedLocation = .originalFolder, message text: String? = nil) {
        checksRecordedLocation = checking
        originalFolder.title = checking && location == .originalFolder ? "Checking Original Folder…" : "Open Original Folder"
        revealTrashedItem.title = checking && location == .trashedItem ? "Checking Trash Item…" : "Show in Finder"
        if let text, !isShowingHome { message.stringValue = text }
        updateButtons()
    }

    init(settings: BrowserSettings, startsAtHome: Bool = false) {
        let native = ToolWindowChrome.makeWindow(title: "Traverse Trash", size: .init(width: 1020, height: 720),
            minimumSize: .init(width: 880, height: 580), styleMask: [.titled, .closable, .resizable])
        super.init(window: native)
        native.delegate = self
        buildContent(in: native)
        if startsAtHome, TrashIndicator.isAvailable {
            sectionPicker.selectedSegment = 1
            setHomeSection(true)
        }
        ToolWindowChrome.install(in: native, settings: settings, initialContentSize: .init(width: 1020, height: 720))
        ToolWindowChrome.position(native, relativeTo: NSApp.mainWindow)
        updateSelection()
    }
    required init?(coder: NSCoder) { nil }

    func present(relativeTo parent: NSWindow?, visible: Bool = true) {
        guard let window else { return }
        if !wasPresented { ToolWindowChrome.position(window, relativeTo: parent); wasPresented = true }
        isOpen = true
        ToolWindowCloseMotion.cancel(window)
        if visible {
            showWindow(nil)
            window.makeKeyAndOrderFront(nil)
        }
        if !wasSizedSidebar {
            window.contentView?.layoutSubtreeIfNeeded()
            split.splitView.setPosition(240, ofDividerAt: 0)
            wasSizedSidebar = true
        }
    }
    func showHomeTrashStatus(_ status: TrashIndicator.Status) {
        homeStatusDetail = status.detail
        openHomeTrash.image = TrashIndicator.images[status.level]
        updateScopeText()
    }
    func showHomeContents(_ contents: NativeTrashContents?, message: String, loading: Bool = false, reviewAccess: Bool = false) {
        homeBusy = loading
        homeContents = contents
        homeListingMessage = message
        homeRowsAreCurrent = contents != nil && !loading
        offersHomeAccessReview = contents == nil && !loading && reviewAccess
        homePresentation = UUID()
        setHomeRevealNotice(nil)
        renderHomeContents()
        updateButtons()
    }
    private func renderHomeContents() {
        let expected = homePresentation
        let query = homeFilter.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let observed = homeContents?.items ?? []
        let items = query.isEmpty ? observed : observed.filter { $0.name.localizedStandardContains(query) }
        let filteredCount = "\(items.count.formatted()) of \(observed.count.formatted()) observed items"
        let notice = query.isEmpty || !homeRowsAreCurrent ? homeListingMessage
            : homeContents?.isComplete == false ? "\(filteredCount). Open in Finder to see more." : filteredCount
        homeContent.content = AnyView(HomeTrashListing(items: items, message: notice, loading: homeBusy,
                                                       canReveal: homeRowsAreCurrent, reviewAccess: offersHomeAccessReview ? { [weak self] in
            guard let self, isOpen, isShowingHome, !homeBusy, homePresentation == expected,
                  window?.isKeyWindow == true, window?.attachedSheet == nil else { return }
            let opened = onReviewHomeAccess?() == true
            let guidance = "Choose whether to allow Traverse, then reopen it if macOS asks. Use Refresh to check again."
            setHomeRevealNotice(opened ? guidance : "Open System Settings → Privacy & Security → Full Disk Access. " + guidance)
        } : nil, selectionChanged: { [weak self] in
            guard let self, homePresentation == expected else { return }
            homeFocus = UUID()
            if homeRowsAreCurrent { setHomeRevealNotice(nil) }
        }, action: { [weak self] item, action in
            guard let self, homeRowsAreCurrent else { return }
            let context = HomeRevealContext(presentation: expected, focus: homeFocus)
            guard acceptsHomeReveal(context), item.canRevealInFinder else { return }
            onHomeItemAction?(item, context, action)
        }))
    }
    func beginHomeRefresh() {
        homeBusy = true
        invalidateHomeRows("Checking Home Trash…")
    }
    func deferHomeRefresh() {
        homeBusy = false
        invalidateHomeRows("Home Trash may have changed. Refresh to check again.")
    }
    private func invalidateHomeRows(_ notice: String) {
        homeRowsAreCurrent = false
        offersHomeAccessReview = false
        homePresentation = UUID()
        setHomeRevealNotice(notice)
        renderHomeContents()
        updateButtons()
    }
    func acceptsHomeReveal(_ context: HomeRevealContext) -> Bool {
        isOpen && isShowingHome && homeRowsAreCurrent && !homeBusy && window?.isKeyWindow == true && window?.attachedSheet == nil
            && context == HomeRevealContext(presentation: homePresentation, focus: homeFocus)
    }
    func setHomeRevealNotice(_ notice: String?) {
        homeRevealNotice = notice
        updateScopeText()
    }
    func update(_ next: [OwnedTrashGroupPresentation], message text: String, hasMore: Bool, busy: Bool,
                emptyTitle: String = "No recorded Trash items", offersHistoryReview: Bool = false) {
        let selected = selectedGroupID
        groups = next; self.emptyTitle = emptyTitle; self.offersHistoryReview = offersHistoryReview
        loadMore.isHidden = !hasMore
        message.stringValue = text
        setBusy(busy)
        reloadRecordedGroups(preserving: selected, selectFirstIfUnfiltered: true)
    }

    func showRecordedItem(groupID: UUID, entryID: Int) {
        sectionPicker.selectedSegment = 0
        setHomeSection(false)
        groupFilter.stringValue = ""
        reloadRecordedGroups(preserving: groupID)
        if let group = selectedGroup, let row = group.entries.firstIndex(where: { $0.id == entryID }) {
            itemsTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            itemsTable.scrollRowToVisible(row)
            groupsTable.scrollRowToVisible(groupsTable.selectedRow)
        }
    }

    private var groupFilterQuery: String { groupFilter.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func reloadRecordedGroups(preserving selected: UUID?, selectFirstIfUnfiltered: Bool = false) {
        originalFolderSelectionRevision = UUID()
        let query = groupFilterQuery
        displayedGroups = query.isEmpty ? groups : groups.filter { group in
            group.entries.contains { $0.originalURL.path.localizedStandardContains(query) }
        }
        isUpdating = true
        groupsTable.reloadData()
        let row = selected.flatMap { id in displayedGroups.firstIndex(where: { $0.id == id }) }
        if let row { groupsTable.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        else if selectFirstIfUnfiltered, query.isEmpty, !displayedGroups.isEmpty {
            groupsTable.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        } else { groupsTable.deselectAll(nil) }
        isUpdating = false
        updateSelection()
    }
    func setBusy(_ busy: Bool, message text: String? = nil, locksSelection: Bool = false) {
        isBusy = busy
        selectionLocked = busy && locksSelection
        groupsTable.isEnabled = !selectionLocked
        groupFilter.isEnabled = !selectionLocked
        itemsTable.isEnabled = !selectionLocked
        if let text { message.stringValue = text }
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        loadMore.isEnabled = !busy
        updateButtons()
    }
    private func updateButtons() {
        refresh.isEnabled = isShowingHome ? !homeBusy : !isBusy
        restore.isEnabled = !isBusy && selectedGroup?.canRestore == true
        restoreItem.isHidden = selectedGroup?.canRestoreSelected != true || (selectedGroup?.retainedCount ?? 0) < 2
        restoreItem.isEnabled = !isBusy && !restoreItem.isHidden && selectedItem?.isRetained == true
        checkRestore.isHidden = selectedGroup?.canCheckRestore != true
        checkRestore.isEnabled = !isBusy && !checkRestore.isHidden
        remove.isEnabled = !isBusy && selectedGroup?.canDelete == true
        review.isHidden = selectedGroup?.needsReview != true && !offersHistoryReview
        review.isEnabled = !isBusy && (selectedGroup != nil || offersHistoryReview)
        review.title = selectedGroup == nil ? "Review History…" : "Review Operation…"
        originalFolder.isHidden = itemForOriginalFolder == nil
        originalFolder.isEnabled = !isShowingHome && !isBusy && !checksRecordedLocation && !originalFolder.isHidden
        revealTrashedItem.isHidden = itemForTrashReveal == nil || onRevealTrashedItem == nil
        revealTrashedItem.isEnabled = !isShowingHome && !isBusy && !checksRecordedLocation && !revealTrashedItem.isHidden
        restoreAs.isHidden = itemForRestoreAs == nil || onRestoreAs == nil
        restoreAs.isEnabled = !isShowingHome && !isBusy && !restoreAs.isHidden
    }
    private func buildContent(in native: NSWindow) {
        let heading = label("Traverse Trash", size: 23, weight: .semibold)
        scope.textColor = .secondaryLabelColor
        let spacer = NSView(); spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let titleRow = stack([heading, spacer, openHomeTrash, refresh], orientation: .horizontal)
        titleRow.alignment = .centerY
        titleRow.heightAnchor.constraint(equalTo: heading.heightAnchor).isActive = true
        refresh.target = self; refresh.action = #selector(refreshPressed(_:))
        refresh.setAccessibilityLabel("Refresh recorded Traverse Trash items")
        sectionPicker.selectedSegment = 0
        sectionPicker.target = self; sectionPicker.action = #selector(changeSection(_:))
        sectionPicker.setAccessibilityIdentifier("trash-content-source")
        sectionPicker.setAccessibilityLabel("Trash location")
        sectionPicker.isHidden = !TrashIndicator.isAvailable
        openHomeTrash.target = self; openHomeTrash.action = #selector(openHomeTrashPressed(_:))
        openHomeTrash.imagePosition = .imageLeading
        openHomeTrash.isHidden = !TrashIndicator.isAvailable
        openHomeTrash.setAccessibilityHelp("Open the macOS Home Trash to see items from other apps.")
        loadMore.target = self; loadMore.action = #selector(loadMorePressed(_:))
        restore.target = self; restore.action = #selector(restorePressed(_:))
        restoreItem.target = self; restoreItem.action = #selector(restoreItemPressed(_:))
        checkRestore.target = self; checkRestore.action = #selector(checkRestorePressed(_:))
        remove.target = self; remove.action = #selector(deletePressed(_:))
        review.target = self; review.action = #selector(reviewPressed(_:))
        originalFolder.target = self; originalFolder.action = #selector(openOriginalFolderPressed(_:))
        originalFolder.setAccessibilityIdentifier("owned-trash-original-folder")
        revealTrashedItem.target = self; revealTrashedItem.action = #selector(revealTrashedItemPressed(_:))
        revealTrashedItem.setAccessibilityIdentifier("owned-trash-reveal-item")
        revealTrashedItem.toolTip = "Check this item at its recorded Trash location."
        restoreAs.target = self
        restoreAs.action = #selector(restoreAsPressed(_:))
        restoreAs.toolTip = "Restore the selected item under a different name in its original folder."
        restoreAs.setAccessibilityIdentifier("owned-trash-restore-as")
        remove.contentTintColor = InterfaceStatusTone.error.nativeColor
        for button in [openHomeTrash, refresh, loadMore, restore, restoreItem, checkRestore, remove, review, originalFolder, revealTrashedItem, restoreAs] {
            button.bezelStyle = .rounded
        }

        groupsTable.style = .sourceList; groupsTable.headerView = nil
        groupsTable.addTableColumn(NSTableColumn(identifier: .init("group")))
        groupsTable.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        groupsTable.setAccessibilityLabel("Groups moved to Trash using Traverse")
        InterfaceMetrics.setRowHeight(groupsTable, base: 60)
        for table in [groupsTable, itemsTable] {
            table.dataSource = self; table.delegate = self
            table.backgroundColor = .clear; table.allowsMultipleSelection = false
            table.allowsColumnReordering = false
        }
        for (id, title, width) in [("name", "Name", 220.0), ("status", "Status", 170.0),
                                  ("size", "Recorded Size", 110.0), ("folder", "Original Folder", 210.0)] {
            let column = NSTableColumn(identifier: .init(id)); column.title = title; column.width = width
            column.minWidth = id == "status" ? 140 : id == "name" ? 140 : 80
            itemsTable.addTableColumn(column)
        }
        itemsTable.columnAutoresizingStyle = .noColumnAutoresizing
        itemsTable.setAccessibilityLabel("Items in the selected Trash group")
        itemsTable.selectionHighlightStyle = .regular
        InterfaceMetrics.setRowHeight(itemsTable, base: 31)
        let groupsScroll = scroll(groupsTable), itemsScroll = scroll(itemsTable)
        for view in [groupsScroll, itemsScroll] {
            view.setContentHuggingPriority(.init(1), for: .vertical)
            view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        }
        itemsScroll.hasHorizontalScroller = true
        let groupHeading = label("Moved with Traverse", size: 12, color: .secondaryLabelColor, weight: .semibold)
        groupFilter.placeholderString = "Filter loaded groups"
        groupFilter.setAccessibilityLabel("Filter Trash groups by item or original folder")
        groupFilter.setAccessibilityIdentifier("recorded-trash-filter")
        groupFilter.sendsSearchStringImmediately = true
        groupFilter.target = self; groupFilter.action = #selector(filterRecordedGroups(_:))
        let left = stack([groupHeading, groupFilter, groupsScroll, loadMore], orientation: .vertical, spacing: 12)
        groupsScroll.widthAnchor.constraint(equalTo: left.widthAnchor).isActive = true
        groupFilter.widthAnchor.constraint(equalTo: left.widthAnchor).isActive = true
        let leftHost = NSView(); pin(left, inside: leftHost, inset: 14)
        let preferredSidebar = leftHost.widthAnchor.constraint(equalToConstant: 240)
        preferredSidebar.priority = .defaultLow; preferredSidebar.isActive = true
        let leftController = NSViewController(); leftController.view = leftHost
        let leftItem = NSSplitViewItem(sidebarWithViewController: leftController)
        leftItem.minimumThickness = 180; leftItem.maximumThickness = 380; leftItem.canCollapse = false
        split.addSplitViewItem(leftItem)

        explanation.textColor = .secondaryLabelColor; explanation.maximumNumberOfLines = 0
        selectedHeading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let reviewActions = stack([originalFolder, revealTrashedItem, restoreAs, checkRestore, review], orientation: .horizontal)
        reviewActions.detachesHiddenViews = true
        let right = stack([selectedHeading, date, itemsScroll, explanation, reviewActions], orientation: .vertical, spacing: 14)
        itemsScroll.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true
        itemsScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        explanation.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true
        pin(right, inside: detailHost, inset: 20)
        let detailController = NSViewController(); detailController.view = detailHost
        let rightItem = NSSplitViewItem(viewController: detailController); rightItem.minimumThickness = 430
        split.addSplitViewItem(rightItem); split.splitView.dividerStyle = .thin
        split.view.translatesAutoresizingMaskIntoConstraints = false
        split.view.heightAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true

        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        spinner.setContentHuggingPriority(.required, for: .horizontal)
        message.textColor = .secondaryLabelColor; message.maximumNumberOfLines = 2
        let status = stack([spinner, message], orientation: .horizontal)
        status.heightAnchor.constraint(equalTo: message.heightAnchor).isActive = true
        footer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let buttonSpacer = NSView(); buttonSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = stack([footer, buttonSpacer, remove, restoreItem, restore], orientation: .horizontal, spacing: 10)
        actions.detachesHiddenViews = true
        actions.heightAnchor.constraint(equalTo: restore.heightAnchor).isActive = true
        let divider = NSBox(); divider.boxType = .separator
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true
        // Extra height belongs to the lists. Unconstrained horizontal spacers
        // otherwise let AppKit stretch the title/actions into empty rows.
        for view in [heading, titleRow, scope, groupHeading, groupFilter, loadMore, selectedHeading, date,
                     explanation, reviewActions, status, message, actions] {
            view.setContentHuggingPriority(.required, for: .vertical)
            view.setContentCompressionResistancePriority(.required, for: .vertical)
        }
        split.view.setContentHuggingPriority(.init(1), for: .vertical)
        let recorded = stack([split.view, status, divider, actions], orientation: .vertical, spacing: 14)
        recorded.setContentHuggingPriority(.init(1), for: .vertical)
        recordedContent = recorded
        homeContent.sizingOptions = []
        homeContent.isHidden = true
        homeContent.setContentHuggingPriority(.init(1), for: .vertical)
        homeFilter.placeholderString = "Filter by name"
        homeFilter.setAccessibilityLabel("Filter Home Trash by Name")
        homeFilter.setAccessibilityIdentifier("home-trash-filter")
        homeFilter.sendsSearchStringImmediately = true
        homeFilter.target = self; homeFilter.action = #selector(filterHomeRows(_:))
        homeFilter.isHidden = true
        homeFilter.widthAnchor.constraint(equalToConstant: 215).interfaceScaled.isActive = true
        let sectionRow = stack([sectionPicker, NSView(), homeFilter], orientation: .horizontal)
        sectionRow.detachesHiddenViews = true
        sectionRow.isHidden = !TrashIndicator.isAvailable
        sectionRow.setContentHuggingPriority(.required, for: .vertical)
        sectionRow.heightAnchor.constraint(equalTo: sectionPicker.heightAnchor).isActive = true
        let root = stack([titleRow, scope, sectionRow, recorded, homeContent], orientation: .vertical, spacing: 14)
        root.detachesHiddenViews = true
        let host = NSView(); pin(root, inside: host, inset: 20)
        let controller = NSViewController(); controller.view = host; controller.addChild(split)
        native.contentViewController = controller
        for view in [titleRow, scope, sectionRow, recorded, homeContent] {
            view.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        }
        for view in [split.view, status, divider, actions] {
            view.widthAnchor.constraint(equalTo: recorded.widthAnchor).isActive = true
        }
        message.setAccessibilityIdentifier("owned-trash-status")
        restore.setAccessibilityIdentifier("owned-trash-restore-group")
        restoreItem.setAccessibilityIdentifier("owned-trash-restore-item")
        checkRestore.setAccessibilityIdentifier("owned-trash-check-restore")
        remove.setAccessibilityIdentifier("owned-trash-delete-group")
    }
    private func scroll(_ table: NSTableView) -> NSScrollView {
        let result = NSScrollView(); result.documentView = table
        result.hasVerticalScroller = true; result.autohidesScrollers = true
        result.drawsBackground = false; result.borderType = .noBorder
        return result
    }
    private func updateSelection() {
        let hasNoMatch = !groupFilterQuery.isEmpty && displayedGroups.isEmpty
        selectedHeading.stringValue = selectedGroup?.title ?? (hasNoMatch ? "No loaded groups match" : groups.isEmpty ? emptyTitle : "Select a group")
        selectedHeading.toolTip = selectedGroup?.title
        date.stringValue = selectedGroup.map { "Moved together · " + $0.createdAt.formatted(date: .abbreviated, time: .shortened) } ?? ""
        explanation.stringValue = selectedGroup?.explanation ?? (hasNoMatch
            ? (loadMore.isHidden ? "Change the filter to find another item or original folder."
                : "Change the filter or load earlier items.")
            : "Only successful moves recorded by Traverse appear here.")
        itemsTable.deselectAll(nil); itemsTable.reloadData()
        if let selectedGroup {
            footer.stringValue = "\(selectedGroup.entries.count.formatted()) \(selectedGroup.entries.count == 1 ? "item" : "items")"
                + (selectedGroup.recordedBytes.map { " · " + FileSizeText.unsigned($0) + " recorded" } ?? "")
            restore.title = if selectedGroup.retainedCount == 1 { "Restore Item" }
                else if selectedGroup.retainedCount < selectedGroup.entries.count { "Restore Remaining Items" }
                else { "Restore \(selectedGroup.entries.count.formatted()) Items" }
        } else { footer.stringValue = ""; restore.title = "Restore Items" }
        updateButtons()
    }
    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === groupsTable ? displayedGroups.count : selectedGroup?.entries.count ?? 0
    }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { !selectionLocked }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdating, let changed = notification.object as? NSTableView else { return }
        originalFolderSelectionRevision = UUID()
        if changed === groupsTable { ToolContentMotion.crossfade(detailHost); updateSelection() }
        else if changed === itemsTable { updateButtons() }
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === groupsTable {
            guard displayedGroups.indices.contains(row) else { return nil }
            let value = displayedGroups[row]
            let primary = label(value.title, weight: .medium)
            let secondary = label(value.createdAt.formatted(date: .abbreviated, time: .shortened)
                + (value.needsReview ? " · Needs review" : ""), size: 11, color: .secondaryLabelColor)
            let content = stack([primary, secondary], orientation: .vertical, spacing: 4)
            let cell = NSTableCellView(); cell.textField = primary; cell.toolTip = value.title
            cell.addSubview(content)
            NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                content.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
                content.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }
        guard let group = selectedGroup, group.entries.indices.contains(row) else { return nil }
        let entry = group.entries[row], id = tableColumn?.identifier.rawValue ?? "name"
        let text: String
        switch id {
        case "folder": text = entry.originalURL.deletingLastPathComponent().path
        case "size": text = entry.recordedByteCount.map(FileSizeText.unsigned) ?? "—"
        case "status": text = entry.stateTitle
        default: text = entry.originalURL.lastPathComponent
        }
        let field = label(text); field.toolTip = text
        let cell = NSTableCellView(); cell.textField = field
        if id == "name" {
            let icon = NSImageView(image: BrowserCellSymbols.image(.classify(name: text, kind: entry.isDirectory ? "directory" : "file")) ?? NSImage())
            icon.contentTintColor = FileOpeningSymbol.tint(.ordinary, directory: entry.isDirectory)
            let content = stack([icon, field], orientation: .horizontal, spacing: 8)
            cell.addSubview(content)
            NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 18).interfaceScaled,
                icon.heightAnchor.constraint(equalToConstant: 18).interfaceScaled,
                content.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                content.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                content.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        } else {
            field.translatesAutoresizingMaskIntoConstraints = false; cell.addSubview(field)
            NSLayoutConstraint.activate([field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
                field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -6),
                field.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        }
        return cell
    }
    private func updateScopeText() {
        if isShowingHome {
            scope.stringValue = homeRevealNotice ?? "Items currently in your Home Trash. Use Finder for its Put Back or Empty Trash commands."
        } else {
            scope.stringValue = ["Items moved to Trash using Traverse.", homeStatusDetail].compactMap { $0 }.joined(separator: "  ")
        }
    }
    private func setHomeSection(_ selected: Bool) {
        originalFolderSelectionRevision = UUID()
        isShowingHome = selected
        recordedContent?.isHidden = selected
        homeContent.isHidden = !selected
        homeFilter.isHidden = !selected
        if !selected { homeFilter.stringValue = "" }
        refresh.setAccessibilityLabel(selected ? "Refresh Home Trash" : "Refresh recorded Traverse Trash items")
        updateScopeText()
        updateButtons()
    }
    @objc private func changeSection(_ sender: NSSegmentedControl) {
        let selected = sender.selectedSegment == 1 && TrashIndicator.isAvailable
        guard selected != isShowingHome else { return }
        setHomeSection(selected)
        onHomeSectionChanged?(selected)
    }
    @objc private func filterHomeRows(_ sender: NSSearchField) {
        guard isShowingHome else { return }
        homePresentation = UUID()
        if homeRowsAreCurrent { setHomeRevealNotice(nil) }
        renderHomeContents()
    }
    @objc private func filterRecordedGroups(_ sender: NSSearchField) {
        guard !isShowingHome, !selectionLocked else { return }
        reloadRecordedGroups(preserving: selectedGroupID)
    }
    @objc private func refreshPressed(_ sender: Any?) {
        guard isShowingHome ? !homeBusy : !isBusy else { return }
        onRefresh?()
    }
    @objc private func openHomeTrashPressed(_ sender: Any?) {
        if onOpenHomeTrash?() != true {
            let unavailable = "The Home Trash could not be opened in Finder."
            if isShowingHome { setHomeRevealNotice(unavailable) }
            else { message.stringValue = unavailable }
        }
    }
    @objc private func loadMorePressed(_ sender: Any?) { if !isBusy { onLoadMore?() } }
    @objc private func restorePressed(_ sender: Any?) {
        guard !isShowingHome, !isBusy, let group = selectedGroup, group.canRestore else { return }
        let single = group.canRestoreSelected && group.retainedCount == 1 ? group.entries.first(where: \.isRetained)?.id : nil
        onRestore?(group.id, single)
    }
    @objc private func restoreItemPressed(_ sender: Any?) {
        if !isShowingHome, restoreItem.isEnabled, let group = selectedGroup, let item = selectedItem, item.isRetained {
            onRestore?(group.id, item.id)
        }
    }
    @objc private func restoreAsPressed(_ sender: Any?) {
        guard restoreAs.isEnabled, let group = selectedGroup, let item = itemForRestoreAs else { return }
        onRestoreAs?(group.id, item.id)
    }
    @objc private func checkRestorePressed(_ sender: Any?) {
        if !isShowingHome, checkRestore.isEnabled, let group = selectedGroup { onCheckRestore?(group.id) }
    }
    @objc private func deletePressed(_ sender: Any?) {
        if !isShowingHome, !isBusy, let group = selectedGroup, group.canDelete { onDelete?(group.id) }
    }
    @objc private func reviewPressed(_ sender: Any?) { if !isShowingHome, !isBusy { onReview?(selectedGroupID) } }
    @objc private func openOriginalFolderPressed(_ sender: Any?) {
        guard originalFolder.isEnabled, let group = selectedGroup, let item = itemForOriginalFolder else { return }
        onOpenOriginalFolder?(group.id, item.id)
    }
    @objc private func revealTrashedItemPressed(_ sender: Any?) {
        guard revealTrashedItem.isEnabled, let group = selectedGroup, let item = itemForTrashReveal else { return }
        onRevealTrashedItem?(group.id, item.id)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { ToolWindowCloseMotion.shouldClose(sender) }
    func windowDidBecomeKey(_ notification: Notification) { if isOpen && isShowingHome { onHomeActivated?() } }
    func windowDidResignKey(_ notification: Notification) { homeFocus = UUID(); originalFolderSelectionRevision = UUID() }
    func windowWillClose(_ notification: Notification) {
        isOpen = false; onClose?()
        originalFolderSelectionRevision = UUID()
        homeFilter.stringValue = ""
        showHomeContents(nil, message: "")
        groupFilter.stringValue = ""; groups = []
        reloadRecordedGroups(preserving: nil)
    }
}

private struct HomeTrashListing: View {
    struct Row: Identifiable {
        let item: NativeTrashContents.Item
        var id: Data { Data(item.name.utf8) }
        var name: String { item.name }
        var sizeOrder: Int64 { item.byteCount ?? -1 }
        var dateAddedOrder: Date { item.addedAt ?? .distantPast }

        var kind: String {
            switch item.kind {
            case .file: "File"
            case .directory: "Folder"
            case .symbolicLink: "Symbolic link"
            default: "Other"
            }
        }
    }

    let items: [NativeTrashContents.Item]
    let message: String
    let loading: Bool
    let canReveal: Bool
    let reviewAccess: (() -> Void)?
    let selectionChanged: () -> Void
    let action: (NativeTrashContents.Item, OwnedTrashWindow.HomeItemAction) -> Void
    @State private var selection: Data?
    @State private var sortOrder: [KeyPathComparator<Row>] = [.init(\.dateAddedOrder, order: .reverse)]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Table(items.map(Row.init).sorted(using: sortOrder), selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Name", value: \.name) { row in
                    Text(row.item.name).lineLimit(1).truncationMode(.middle).help(row.item.name)
                }
                .width(min: 180, ideal: 300)
                TableColumn("Kind", value: \.kind).width(min: 75, ideal: 95, max: 120)
                TableColumn("Size", value: \.sizeOrder) { row in Text(row.item.byteCount.map(FileSizeText.string) ?? "—") }
                    .width(min: 75, ideal: 110, max: 128)
                TableColumn("Date Added", value: \.dateAddedOrder) { row in
                    if let date = row.item.addedAt { Text(date, format: .dateTime.year().month().day().hour().minute()) }
                    else { Text("—").accessibilityLabel("Date added unavailable") }
                }
                .width(min: 120, ideal: 165, max: 196)
                TableColumn("Modified", value: \.item.modifiedAt) { row in
                    Text(row.item.modifiedAt, format: .dateTime.year().month().day().hour().minute())
                }
                .width(min: 120, ideal: 165, max: 196)
            }
            .accessibilityLabel("Home Trash items")
            .onChange(of: selection) { _, _ in selectionChanged() }
            .contextMenu(forSelectionType: Data.self) { ids in
                if canReveal, ids.count == 1, let id = ids.first,
                   let item = items.first(where: { Data($0.name.utf8) == id }), item.canRevealInFinder {
                    Button("Find in Recent Traverse Trash") { action(item, .findRecordedItem) }
                    Button("Show in Finder") { action(item, .reveal) }
                }
            }
            HStack {
                DelayedActivityIndicator(active: loading, label: "Checking Home Trash")
                Text(message).interfaceFont(.caption).foregroundStyle(.secondary)
                if let reviewAccess {
                    Button("Full Disk Access…", action: reviewAccess)
                        .accessibilityIdentifier("home-trash-review-access")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
