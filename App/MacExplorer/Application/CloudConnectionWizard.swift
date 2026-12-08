import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore

/// Shared visual building blocks for Traverse's categorized connection wizards
/// (`CloudConnectionWizard` and `NetworkConnectionWizard`), keeping both
/// visually unified in calm monochrome Liquid Glass with zero badge clipping.
@MainActor
enum ConnectionWizardStyle {
    struct PendingOAuthProvider: Sendable {
        let id: String
        let title: String
        let detail: String
        let disclaimer: String
        let alternativeTitle: String?
        let alternativeRoute: CloudConnectionChooser.Route?
        let mark: BrowserProviderMark

        @MainActor func icon(maximumSize: CGFloat) -> NSImage? {
            mark.image(maximumSize: maximumSize)
        }
    }

    static func pendingOAuthProviders(excluding activeRoutes: [CloudConnectionChooser.Route]) -> [PendingOAuthProvider] {
        var items: [PendingOAuthProvider] = []
        if !activeRoutes.contains(.googleDrive) {
            items.append(.init(
                id: "pending-google-drive",
                title: "Google Drive",
                detail: "Direct Google Drive sign-in · Not enabled in this build",
                disclaimer: "Direct Google Drive sign-in is not enabled in this build. You can still browse Google Drive for desktop under Synced Folders.",
                alternativeTitle: "Use Google Drive on this Mac",
                alternativeRoute: .syncedDrive(.googleDrive),
                mark: .googleDrive
            ))
        }
        if !activeRoutes.contains(.oneDrive) {
            items.append(.init(
                id: "pending-onedrive",
                title: "Microsoft OneDrive",
                detail: "Direct Microsoft sign-in (Personal & Work/School) · Not enabled in this build",
                disclaimer: "Direct OneDrive sign-in is not enabled in this build. You can still browse OneDrive on this Mac under Synced Folders.",
                alternativeTitle: "Use OneDrive on this Mac",
                alternativeRoute: .syncedDrive(.oneDrive),
                mark: .oneDrive
            ))
        }
        let hasDropboxPersonal = activeRoutes.contains(.dropbox(.personalDropbox))
        let hasDropboxAppFolder = activeRoutes.contains(.dropbox(.appFolder))
        if !hasDropboxPersonal && !hasDropboxAppFolder {
            items.append(.init(
                id: "pending-dropbox",
                title: "Dropbox",
                detail: "Direct Dropbox sign-in · Not enabled in this build",
                disclaimer: "Direct Dropbox sign-in is not enabled in this build. You can still browse Dropbox on this Mac under Synced Folders.",
                alternativeTitle: "Use Dropbox on this Mac",
                alternativeRoute: .syncedDrive(.dropboxDrive),
                mark: .dropbox
            ))
        }
        if !activeRoutes.contains(.pCloudAPI) {
            items.append(.init(
                id: "pending-pcloud-api",
                title: "pCloud Direct API",
                detail: "Direct pCloud sign-in · Not enabled in this build",
                disclaimer: "Direct pCloud sign-in is not enabled in this build. You can connect right now via pCloud (WebDAV) under Self-Hosted & WebDAV.",
                alternativeTitle: "Use pCloud (WebDAV)",
                alternativeRoute: .webDAV(.pCloud),
                mark: .webDAV(.pCloud)
            ))
        }
        return items
    }

    /// Appearance-aware monochrome pill so Light/Dark mode switches never freeze stale CGColors.
    @MainActor
    private final class AppearanceAwareTagView: NSView {
        private let subdued: Bool
        init(subdued: Bool) {
            self.subdued = subdued
            super.init(frame: .zero)
            wantsLayer = true
            layer?.cornerRadius = 4.5
            layer?.borderWidth = 0.75
            applyAppearanceColors()
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyAppearanceColors()
        }
        private func applyAppearanceColors() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(subdued ? 0.22 : 0.34).cgColor
                layer?.borderColor = NSColor.separatorColor.withAlphaComponent(subdued ? 0.45 : 0.65).cgColor
            }
        }
    }

    /// Calm monochrome Liquid Glass hairline pill that never clips horizontally.
    static func makeMonochromeTag(_ title: String, subdued: Bool = false) -> NSView {
        let container = AppearanceAwareTagView(subdued: subdued)
        container.translatesAutoresizingMaskIntoConstraints = false
        container.setContentHuggingPriority(.required, for: .horizontal)
        container.setContentCompressionResistancePriority(.required, for: .horizontal)

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 9.5, weight: .medium)
        label.textColor = subdued ? .tertiaryLabelColor : .secondaryLabelColor
        label.lineBreakMode = .byClipping
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 1.5),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -1.5),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
        ])
        return container
    }

    static func styleCategoryRail(_ container: NSVisualEffectView) {
        container.material = .sidebar
        container.blendingMode = .withinWindow
        container.wantsLayer = true
        container.layer?.cornerRadius = 10
        container.layer?.borderWidth = 0.5
        container.effectiveAppearance.performAsCurrentDrawingAppearance {
            container.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        }
        container.translatesAutoresizingMaskIntoConstraints = false
    }

    static func styleCategoryButton(_ button: NSButton, active: Bool) {
        button.effectiveAppearance.performAsCurrentDrawingAppearance {
            button.layer?.backgroundColor = active
                ? NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor
                : NSColor.clear.cgColor
        }
        button.contentTintColor = active ? .controlAccentColor : .labelColor
        button.setAccessibilityRole(.radioButton)
        button.setAccessibilityValue(active ? 1 : 0)
    }
}

/// DBeaver-inspired categorized New Connection Wizard for Cloud & Storage providers.
///
/// Organizes open/reconnect tabs, macOS-synced drives, direct cloud drives
/// (including subdued W.I.P. OAuth providers with clear non-interrupting notes),
/// self-hosted/WebDAV servers, and S3-compatible object storage with live search
/// and calm monochrome Liquid Glass capability tags.
@MainActor
final class CloudConnectionWizard: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    enum Category: String, CaseIterable, Identifiable {
        case all = "All Providers"
        case active = "Open & Reconnect"
        case cloudDrives = "Cloud Drives"
        case selfHosted = "Self-Hosted & WebDAV"
        case objectStorage = "Object Storage"
        case synced = "Synced on This Mac"

        var id: String { rawValue }

        var symbolName: String {
            switch self {
            case .all: "square.grid.2x2"
            case .active: "bolt.horizontal.circle"
            case .synced: "laptopcomputer"
            case .cloudDrives: "icloud"
            case .selfHosted: "server.rack"
            case .objectStorage: "externaldrive.connected.to.line.below"
            }
        }

        static func category(for route: CloudConnectionChooser.Route) -> Category {
            switch route {
            case .connected, .reconnect: .active
            case .syncedDrive, .syncedFolder: .synced
            case .googleDrive, .dropbox, .oneDrive, .pCloudAPI, .kDriveAPI, .koofrAPI: .cloudDrives
            case .webDAV, .seafile: .selfHosted
            case .s3Bucket: .objectStorage
            }
        }
    }

    struct ProviderCapabilities {
        let tags: [String]
        let note: String?

        static func forRoute(_ route: CloudConnectionChooser.Route) -> Self {
            switch route {
            case .connected:
                return .init(tags: ["Connected"], note: "Switch directly to this open connection tab.")
            case .reconnect:
                return .init(tags: ["Needs Sign-In"], note: "Re-authenticate this account in place without losing your tab.")
            case .syncedDrive(.iCloud):
                return .init(tags: ["macOS Sync", "Read & Write", "Editor"],
                             note: "Managed natively by macOS iCloud Drive with local file operations.")
            case .syncedDrive, .syncedFolder:
                return .init(tags: ["macOS Sync", "Read & Write", "Editor"],
                             note: "Uses the local synced folder on this Mac; the provider app handles background sync.")
            case .googleDrive:
                return .init(tags: ["Read & Write", "Auto-Refresh", "Editor"],
                             note: "Full My Drive & Shared Drive browsing, uploads, Google Docs edits, and automatic token refresh.")
            case .oneDrive:
                return .init(tags: ["Read & Write", "Auto-Refresh", "Editor"],
                             note: "Personal and Work/School Microsoft accounts · uploads, versions, sharing, media details, and auto-refresh.")
            case .dropbox(.personalDropbox):
                return .init(tags: ["Read & Write", "Auto-Refresh", "Editor"],
                             note: "Full personal Dropbox browsing, uploads, versions, and automatic session refresh.")
            case .dropbox(.appFolder):
                return .init(tags: ["App Folder", "Read & Write", "Auto-Refresh"],
                             note: "Scoped exclusively to the Traverse App Folder inside Dropbox for extra isolation.")
            case .s3Bucket:
                return .init(tags: ["Read & Write", "Editor"],
                             note: "Supports AWS S3, Cloudflare R2, Backblaze B2, Wasabi, Scaleway, DigitalOcean Spaces, and compatible endpoints.")
            case .webDAV(.nextcloud), .webDAV(.ownCloudServer), .webDAV(.openCloud), .webDAV(.ownCloudInfiniteScale):
                return .init(tags: ["Read & Write", "Editor"],
                             note: "Supports browsing, uploads, text editing, tags/favorites, and version history where enabled by the server.")
            case .webDAV:
                return .init(tags: ["WebDAV", "Editor"],
                             note: "Write and upload permissions depend on the WebDAV server configuration and connection options.")
            case .seafile:
                return .init(tags: ["Read & Write", "Editor"],
                             note: "Supports library browsing, file uploads, text editing, starred items, and Trash.")
            case .kDriveAPI:
                return .init(tags: ["API Token", "Opt-In Write", "Editor"],
                             note: "Connect directly with an Infomaniak kDrive API token. Enable copies, renames, or Trash as needed.")
            case .koofrAPI:
                return .init(tags: ["App Password", "Opt-In Write", "Editor"],
                             note: "Connect directly with your Koofr email and app password. Enable write permissions in the connection sheet.")
            case .pCloudAPI:
                return .init(tags: ["OAuth", "Opt-In Write", "Editor"],
                             note: "Direct pCloud API access with regional routing and opt-in uploads, folder creation, and Trash.")
            }
        }
    }

    private enum RowItem {
        case active(CloudConnectionChooser.Choice)
        case pending(ConnectionWizardStyle.PendingOAuthProvider)

        var category: Category {
            switch self {
            case .active(let choice): Category.category(for: choice.route)
            case .pending: .cloudDrives
            }
        }

        var title: String {
            switch self {
            case .active(let choice): choice.title
            case .pending(let pending): pending.title
            }
        }

        var detail: String {
            switch self {
            case .active(let choice): choice.detail
            case .pending(let pending): pending.detail
            }
        }
    }

    private let choices: [CloudConnectionChooser.Choice]
    private let allItems: [RowItem]
    private let initialRoute: CloudConnectionChooser.Route?
    private let usesFilter: Bool

    private var selectedCategory: Category = .all
    private var visibleItems: [RowItem] = []
    private var categoryButtons: [Category: NSButton] = [:]

    private let sheetWindow: NSWindow
    private let searchField = NSSearchField()
    private let tableView = NSTableView()
    private let noteLabel = NSTextField(labelWithString: "")
    private let alternativeButton = NSButton(title: "", target: nil, action: nil)
    private let confirmButton = NSButton(title: "Open", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)

    private var continuation: CheckedContinuation<CloudConnectionChooser.Route?, Never>?
    private var resolved = false
    private(set) var isReturningKeyFocus = false

    #if DEBUG
    var contentForVerification: NSView? { sheetWindow.contentView }
    #endif

    init(choices: [CloudConnectionChooser.Choice], selected: CloudConnectionChooser.Route?,
         includePendingProviders: Bool = true) {
        self.choices = choices
        self.initialRoute = selected
        let pending = includePendingProviders
            ? ConnectionWizardStyle.pendingOAuthProviders(excluding: choices.map(\.route)).map(RowItem.pending)
            : []
        self.allItems = choices.map(RowItem.active) + pending
        self.usesFilter = allItems.count > 6
        self.visibleItems = allItems
        self.sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 530),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        super.init()
        buildUI()
        applyFilter(preserving: selected)
    }

    private func buildUI() {
        sheetWindow.title = "Cloud Storage"
        sheetWindow.isReleasedWhenClosed = false

        let root = NSView(frame: sheetWindow.contentRect(forFrameRect: sheetWindow.frame))
        root.translatesAutoresizingMaskIntoConstraints = false

        let titleLabel = NSTextField(labelWithString: "Cloud & Storage Connections")
        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        let subtitleLabel = NSTextField(labelWithString: "Choose a category or search across supported providers")
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor

        let headerText = NSStackView(views: [titleLabel, subtitleLabel])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 2
        headerText.translatesAutoresizingMaskIntoConstraints = false

        searchField.placeholderString = "Filter providers or open connections"
        searchField.setAccessibilityLabel("Filter cloud providers")
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.isHidden = !usesFilter

        // Left Category Rail
        let railContainer = NSVisualEffectView()
        ConnectionWizardStyle.styleCategoryRail(railContainer)

        let railStack = NSStackView()
        railStack.orientation = .vertical
        railStack.alignment = .leading
        railStack.spacing = 4
        railStack.setAccessibilityRole(.radioGroup)
        railStack.setAccessibilityLabel("Connection categories")
        railStack.translatesAutoresizingMaskIntoConstraints = false

        let availableCategories = Category.allCases.filter { category in
            category == .all || allItems.contains { $0.category == category }
        }
        for category in availableCategories {
            let count = category == .all
                ? allItems.count
                : allItems.filter { $0.category == category }.count
            let button = NSButton(title: " \(category.rawValue) (\(count))", target: self, action: #selector(selectCategoryButton(_:)))
            button.bezelStyle = .recessed
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 7
            button.alignment = .left
            button.contentTintColor = .labelColor
            button.font = .systemFont(ofSize: 12, weight: .medium)
            if let img = NSImage(systemSymbolName: category.symbolName, accessibilityDescription: category.rawValue) {
                button.image = img
                button.imagePosition = .imageLeading
            }
            button.identifier = NSUserInterfaceItemIdentifier(category.rawValue)
            button.translatesAutoresizingMaskIntoConstraints = false
            button.widthAnchor.constraint(equalToConstant: 210).isActive = true
            button.heightAnchor.constraint(equalToConstant: 28).isActive = true
            categoryButtons[category] = button
            railStack.addArrangedSubview(button)
        }
        railContainer.addSubview(railStack)

        // Right Provider Table
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("provider"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 60
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.backgroundColor = .clear
        tableView.style = .inset
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(confirmSelection)

        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .bezelBorder
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 10
        scroll.translatesAutoresizingMaskIntoConstraints = false

        // Capability / Disclaimer Strip
        noteLabel.font = .systemFont(ofSize: 11.5)
        noteLabel.textColor = .secondaryLabelColor
        noteLabel.lineBreakMode = .byWordWrapping
        noteLabel.maximumNumberOfLines = 2
        noteLabel.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        // Footer
        alternativeButton.target = self
        alternativeButton.action = #selector(openAlternativeSelection)
        alternativeButton.bezelStyle = .rounded
        alternativeButton.isHidden = true

        cancelButton.target = self
        cancelButton.action = #selector(cancelSheet)
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.bezelStyle = .rounded

        confirmButton.target = self
        confirmButton.action = #selector(confirmSelection)
        confirmButton.keyEquivalent = "\r"
        confirmButton.bezelStyle = .rounded
        confirmButton.setAccessibilityIdentifier("cloud-connection-confirm")

        let footer = NSStackView(views: [alternativeButton, NSView(), cancelButton, confirmButton])
        footer.orientation = .horizontal
        footer.spacing = 8
        footer.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(headerText)
        root.addSubview(searchField)
        root.addSubview(railContainer)
        root.addSubview(scroll)
        root.addSubview(noteLabel)
        root.addSubview(divider)
        root.addSubview(footer)
        sheetWindow.contentView = root

        let bodyTopAnchor = usesFilter ? searchField.bottomAnchor : headerText.bottomAnchor
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 780),
            root.heightAnchor.constraint(equalToConstant: 530),

            headerText.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            headerText.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            headerText.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            searchField.topAnchor.constraint(equalTo: headerText.bottomAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            railContainer.topAnchor.constraint(equalTo: bodyTopAnchor, constant: 12),
            railContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            railContainer.widthAnchor.constraint(equalToConstant: 224),
            railContainer.bottomAnchor.constraint(equalTo: noteLabel.topAnchor, constant: -10),

            railStack.topAnchor.constraint(equalTo: railContainer.topAnchor, constant: 8),
            railStack.leadingAnchor.constraint(equalTo: railContainer.leadingAnchor, constant: 7),
            railStack.trailingAnchor.constraint(equalTo: railContainer.trailingAnchor, constant: -7),

            scroll.topAnchor.constraint(equalTo: railContainer.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: railContainer.trailingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            scroll.bottomAnchor.constraint(equalTo: railContainer.bottomAnchor),

            noteLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            noteLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            noteLabel.bottomAnchor.constraint(equalTo: divider.topAnchor, constant: -10),

            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            divider.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),

            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
        ])

        updateCategoryButtonStyles()
    }

    private func updateCategoryButtonStyles() {
        for (category, button) in categoryButtons {
            ConnectionWizardStyle.styleCategoryButton(button, active: category == selectedCategory)
        }
    }

    @objc private func selectCategoryButton(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let category = Category(rawValue: raw) else { return }
        selectedCategory = category
        updateCategoryButtonStyles()
        applyFilter(preserving: selectedActiveChoice?.route)
    }

    private func applyFilter(preserving preferred: CloudConnectionChooser.Route?) {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        visibleItems = allItems.filter { item in
            if query.isEmpty {
                return selectedCategory == .all || item.category == selectedCategory
            }
            return item.title.localizedCaseInsensitiveContains(query)
                || item.detail.localizedCaseInsensitiveContains(query)
                || item.category.rawValue.localizedCaseInsensitiveContains(query)
        }
        tableView.reloadData()
        if !visibleItems.isEmpty {
            let targetIndex = preferred.flatMap { route in
                visibleItems.firstIndex {
                    if case .active(let choice) = $0 { return choice.route == route }
                    return false
                }
            } ?? 0
            tableView.selectRowIndexes(IndexSet(integer: targetIndex), byExtendingSelection: false)
            tableView.scrollRowToVisible(targetIndex)
        }
        syncSelectionDetails()
    }

    private var selectedItem: RowItem? {
        let row = tableView.selectedRow
        guard row >= 0, visibleItems.indices.contains(row) else { return nil }
        return visibleItems[row]
    }

    private var selectedActiveChoice: CloudConnectionChooser.Choice? {
        if case .active(let choice) = selectedItem { return choice }
        return nil
    }

    private func syncSelectionDetails() {
        switch selectedItem {
        case .active(let choice):
            confirmButton.isEnabled = true
            confirmButton.title = choice.route.confirmationTitle
            alternativeButton.isHidden = true
            let capabilities = ProviderCapabilities.forRoute(choice.route)
            noteLabel.stringValue = capabilities.note ?? choice.detail
        case .pending(let pending):
            confirmButton.isEnabled = false
            confirmButton.title = "Unavailable in This Build"
            noteLabel.stringValue = pending.disclaimer
            if let altRoute = pending.alternativeRoute,
               choices.contains(where: { $0.route == altRoute }),
               let altTitle = pending.alternativeTitle {
                alternativeButton.title = altTitle
                alternativeButton.isHidden = false
            } else {
                alternativeButton.isHidden = true
            }
        case nil:
            confirmButton.isEnabled = false
            confirmButton.title = "Open"
            alternativeButton.isHidden = true
            noteLabel.stringValue = "No matching providers."
        }
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { visibleItems.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard visibleItems.indices.contains(row) else { return nil }
        let item = visibleItems[row]
        let cell = NSTableCellView()

        let iconView = NSImageView()
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        let titleField = NSTextField(labelWithString: item.title)
        titleField.font = .systemFont(ofSize: 13, weight: .semibold)
        titleField.lineBreakMode = .byTruncatingTail
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let badgeStack = NSStackView()
        badgeStack.orientation = .horizontal
        badgeStack.spacing = 4
        badgeStack.setContentHuggingPriority(.required, for: .horizontal)
        badgeStack.setContentCompressionResistancePriority(.required, for: .horizontal)

        let isSubdued: Bool
        switch item {
        case .active(let choice):
            isSubdued = false
            iconView.image = choice.icon(maximumSize: 22)
            let caps = ProviderCapabilities.forRoute(choice.route)
            for tag in caps.tags.prefix(3) {
                badgeStack.addArrangedSubview(ConnectionWizardStyle.makeMonochromeTag(tag))
            }
        case .pending(let pending):
            isSubdued = true
            iconView.image = pending.icon(maximumSize: 22)
            badgeStack.addArrangedSubview(ConnectionWizardStyle.makeMonochromeTag("Coming Soon", subdued: true))
        }

        let topRow = NSStackView(views: [titleField, NSView(), badgeStack])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8

        let detailField = NSTextField(labelWithString: item.detail)
        detailField.font = .systemFont(ofSize: 11)
        detailField.textColor = isSubdued ? .tertiaryLabelColor : .secondaryLabelColor
        detailField.lineBreakMode = .byTruncatingTail

        if isSubdued {
            iconView.alphaValue = 0.55
            titleField.textColor = .secondaryLabelColor
        }

        let textStack = NSStackView(views: [topRow, detailField])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(iconView)
        cell.addSubview(textStack)
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 24),
            iconView.heightAnchor.constraint(equalToConstant: 24),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            textStack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            textStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            topRow.widthAnchor.constraint(equalTo: textStack.widthAnchor),
        ])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        syncSelectionDetails()
    }

    // MARK: - NSSearchFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        applyFilter(preserving: selectedActiveChoice?.route)
    }

    // MARK: - Presentation

    func choose(in window: NSWindow) async -> CloudConnectionChooser.Route? {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.resolved = false
            window.beginSheet(sheetWindow) { [weak self] _ in
                guard let self else { return }
                self.isReturningKeyFocus = true
                if !self.resolved {
                    self.resolved = true
                    self.continuation?.resume(returning: nil)
                    self.continuation = nil
                }
            }
            sheetWindow.makeFirstResponder(tableView)
        }
    }

    @objc private func confirmSelection() {
        guard let route = selectedActiveChoice?.route else { return }
        finish(with: route)
    }

    @objc private func openAlternativeSelection() {
        guard case .pending(let pending) = selectedItem,
              let altRoute = pending.alternativeRoute,
              choices.contains(where: { $0.route == altRoute }) else { return }
        finish(with: altRoute)
    }

    @objc private func cancelSheet() {
        finish(with: nil)
    }

    private func finish(with route: CloudConnectionChooser.Route?) {
        guard !resolved else { return }
        resolved = true
        let pending = continuation
        continuation = nil
        sheetWindow.sheetParent?.endSheet(sheetWindow, returnCode: route == nil ? .cancel : .OK)
        pending?.resume(returning: route)
    }

    #if DEBUG
    func captureForVerification(to url: URL) async throws {
        sheetWindow.layoutIfNeeded()
        guard let content = sheetWindow.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let bounds = content.bounds
        guard let rep = content.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        content.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try png.write(to: url, options: .atomic)
    }
    #endif
}
