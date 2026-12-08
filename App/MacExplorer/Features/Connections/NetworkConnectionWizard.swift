import AppKit
@_spi(ApplicationOwnership) @_spi(Qualification) import NetworkStorage
@_spi(ApplicationOwnership) @_spi(Qualification) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import LocalStorage
@_spi(Qualification) import LocalStorage

/// The catalog selects a setup route. Each connection owner retains its
/// authentication, saved sign-in and connection completion.
@MainActor final class NetworkConnectionWizard {
    enum SyncFolder: CaseIterable, Sendable {
        case proton

        var title: String { "Proton Drive" }
        var detail: String { "Open the Proton Drive folder already available under Finder Locations." }
        var symbolName: String { "lock.shield" }
    }

    enum Route: Equatable, Sendable {
        case smb, sftp, nearby
        case cloud(CloudConnectionChooser.Route)
        case bucket(S3ObjectStorageService)
        case syncFolder(SyncFolder)

        var title: String {
            switch self {
            case .smb: "SMB"
            case .sftp: "SFTP"
            case .nearby: "Find Nearby Servers"
            case .cloud(let route): route.title
            case .syncFolder(let provider): provider.title
            case .bucket(let service): service.name
            }
        }

        var detail: String {
            switch self {
            case .smb: "Server, account and encryption"
            case .sftp: "SSH file transfer with host verification"
            case .nearby: "Find SMB and SFTP services advertised on this network."
            case .syncFolder(let provider): provider.detail
            case .cloud(.webDAV(.standard)): "Read-only · HTTPS WebDAV collection"
            case .cloud(.webDAV(.pydioCells)): "Read-only · Workspaces and personal access token"
            case .cloud(.webDAV(.pCloud)): "Read-only · Choose your pCloud data region"
            case .cloud(.webDAV(.kDrive)): "Read-only · Requires a kDrive plan with WebDAV"
            case .cloud(.webDAV(.fastmail)): "Read-only · Fastmail My Files with a Files app password"
            case .cloud(.webDAV(.synology)): "Read-only · Synology WebDAV Server over HTTPS"
            case .cloud(.webDAV(.koofr)): "Read-only · Koofr app password"
            case .cloud(.koofrAPI): "Read-only browsing and downloads · Koofr app password"
            case .cloud(.webDAV(.hetznerStorageBox)): "Read-only · Requires WebDAV on your Storage Box"
            case .cloud(.webDAV(.openCloud)): "Personal space · Browser sign-in is read-only"
            case .cloud(.webDAV(.ownCloudInfiniteScale)): "Personal space · App token and limited folder actions"
            case .cloud(let route): route.detail
            case .bucket(.compatible): "Read-only · Custom HTTPS endpoint and S3 access keys"
            case .bucket(.amazon): "Bucket, region and access keys · Optional uploads"
            case .bucket(.cloudflare): "Bucket, Cloudflare endpoint and S3 access keys"
            case .bucket: "Read-only · Bucket, region and S3 access keys"
            }
        }

        var section: String {
            switch self {
            case .smb, .sftp, .nearby, .cloud(.webDAV(.synology)): "Network Servers"
            case .cloud(.syncedDrive), .cloud(.syncedFolder), .syncFolder: "Synced Folders"
            case .bucket, .cloud(.s3Bucket): "Object Storage"
            case .cloud: "Cloud Storage"
            }
        }

        var searchTerms: [String] {
            switch self {
            case .smb: ["NAS", "Samba", "Windows file sharing", "smb://"]
            case .sftp: ["SSH", "Secure Shell", "sftp://"]
            case .nearby: ["Bonjour", "local network"]
            case .cloud(.syncedDrive(.iCloud)): ["Apple", "macOS"]
            case .cloud(.syncedDrive(.oneDrive)): ["Microsoft", "File Provider"]
            case .cloud(.syncedDrive(.googleDrive)): ["Google", "File Provider"]
            case .cloud(.syncedDrive(.googleDriveMirror)): ["Google", "Mirrored My Drive", "Offline"]
            case .cloud(.syncedDrive(.dropboxDrive)), .cloud(.syncedDrive(.boxDrive)): ["File Provider", "macOS", "local sync"]
            case .cloud(.syncedFolder): ["File Provider", "macOS", "local sync"]
            case .cloud(.webDAV(.kDrive)): ["WebDAV", "HTTPS", "Infomaniak", "kSuite"]
            case .cloud(.webDAV(.fastmail)): ["WebDAV", "HTTPS", "My Files"]
            case .cloud(.webDAV(.synology)): ["WebDAV", "HTTPS", "DSM", "NAS", "5006"]
            case .cloud(.webDAV): ["WebDAV", "HTTPS"]
            case .cloud(.googleDrive): ["My Drive", "Shared drives"]
            case .cloud(.oneDrive): ["Microsoft account"]
            case .cloud(.koofrAPI): ["Koofr", "REST", "app password"]
            case .bucket, .cloud(.s3Bucket): ["S3", "bucket", "object storage"]
            default: []
            }
        }

        @MainActor var icon: NSImage? {
            let systemName: String
            switch self {
            case .smb: systemName = "server.rack"
            case .sftp: systemName = "terminal"
            case .nearby: systemName = "dot.radiowaves.left.and.right"
            case .syncFolder(let provider): systemName = provider.symbolName
            case .bucket(let service): return BrowserProviderMark.objectStorage(service).image(maximumSize: 18)
            case .cloud(let route): return route.icon(maximumSize: 18)
            }
            return symbol(systemName, title) ?? symbol("cloud", title)
        }

        @MainActor func configure(in browser: BrowserViewController, setup: NetworkConnectionSetup) {
            switch self {
            case .smb: browser.connectionService.present(in: browser, initialProtocol: .smb, setup: setup)
            case .sftp: browser.connectionService.present(in: browser, initialProtocol: .sftp, setup: setup)
            case .nearby: break // Discovery resolves to one of the concrete server forms.
            case .bucket(let service): ApplicationS3Bucket.shared.show(from: browser, setup: setup, initialService: service)
            case .cloud(.webDAV(let provider)): ApplicationWebDAV.shared.show(provider, from: browser, setup: setup)
            case .cloud(.seafile): ApplicationSeafile.shared.show(from: browser, setup: setup)
            case .cloud(.s3Bucket): ApplicationS3Bucket.shared.show(from: browser, setup: setup)
            case .cloud(.dropbox(let access)): ApplicationDropbox.shared.show(from: browser, setup: setup, access: access)
            case .cloud(.oneDrive): ApplicationOneDrive.shared.show(from: browser, setup: setup)
            case .cloud(.googleDrive): ApplicationGoogleDrive.shared.show(from: browser, setup: setup)
            case .cloud(.kDriveAPI): ApplicationKDriveAPI.shared.show(from: browser, setup: setup)
            case .cloud(.pCloudAPI): ApplicationPCloudAPI.shared.show(from: browser, setup: setup)
            case .cloud(.koofrAPI): ApplicationKoofrAPI.shared.show(from: browser, setup: setup)
            case .cloud(.syncedDrive(let drive)):
                guard setup.isCurrent(in: browser) else { return }
                browser.openSyncedCloudDrive(drive, setup: setup)
            case .cloud(.syncedFolder), .syncFolder:
                guard setup.isCurrent(in: browser) else { return }
                browser.presentFolderChooser(remember: false, purpose: .cloudBrowsing, networkSetup: setup)
            case .cloud(let route): route.open(from: browser)
            }
        }

        var confirmationTitle: String? {
            switch self {
            case .cloud(.syncedDrive(.iCloud)) where TraverseAccessPolicy.current == .localUser: "Open Drive"
            case .cloud(.syncedDrive): "Choose Drive…"
            case .cloud(.syncedFolder), .syncFolder: "Choose Folder…"
            case .nearby: "Find Servers…"
            default: nil
            }
        }
    }

    static func available(in browser: BrowserViewController) -> [Route] {
        var routes: [Route] = []
        if SMBConnectionFeature.ordinaryEnabled { routes.append(.smb) }
        if SFTPConnectionFeature.ordinaryEnabled { routes.append(.sftp) }
        if !nearbyTransports(in: routes).isEmpty { routes.append(.nearby) }
        let cloud = CloudConnectionChooser.newConnectionRoutes(in: browser)
        let synology = CloudConnectionChooser.Route.webDAV(.synology)
        if cloud.contains(synology) { routes.append(.cloud(synology)) }
        routes += cloud.filter { route in
            if case .syncedDrive = route { return false }
            return route != .syncedFolder && route != .s3Bucket && route != synology
        }.map(Route.cloud)
        if cloud.contains(.syncedFolder) {
            routes += MacSyncedCloudDrive.allCases.map { .cloud(.syncedDrive($0)) }
            routes += SyncFolder.allCases.map(Route.syncFolder) + [.cloud(.syncedFolder)]
        }
        if cloud.contains(.s3Bucket) {
            routes += S3ObjectStorageService.allCases.dropFirst().map(Route.bucket) + [.bucket(.compatible)]
        }
        return routes
    }

    static func nearbyTransports(in routes: [Route]) -> Set<NearbyNetworkServices.Transport> {
        var transports: Set<NearbyNetworkServices.Transport> = []
        if routes.contains(.smb) { transports.insert(.smb) }
        if routes.contains(.sftp) { transports.insert(.sftp) }
        return transports
    }

    enum ServerAddress: Equatable {
        case smb(SMBConnectionAddress), sftp(SFTPConnectionAddress), webDAV(String), nearby(NearbyNetworkServices.Endpoint)
        case smbServer(host: String, port: UInt16)

        static func isOffered(in routes: [Route]) -> Bool {
            routes.contains(.smb) || routes.contains(.sftp) || routes.contains(.cloud(.webDAV(.standard)))
        }

        init?(_ value: String, routes: [Route]) {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.prefix(6).lowercased() == "smb://", routes.contains(.smb) {
                if let address = try? SMBConnectionAddress(text) { self = .smb(address) }
                else if let server = try? SMBConnectionAddress.setupServer(text) { self = .smbServer(host: server.host, port: server.port) }
                else { return nil }
            } else if text.prefix(7).lowercased() == "sftp://", routes.contains(.sftp), let address = try? SFTPConnectionAddress(text) {
                self = .sftp(address)
            } else if text.prefix(8).lowercased() == "https://", routes.contains(.cloud(.webDAV(.standard))),
                      (try? WebDAVServer(address: text)) != nil {
                self = .webDAV(text)
            } else { return nil }
        }

        var route: Route {
            switch self {
            case .smb, .smbServer: .smb
            case .sftp: .sftp
            case .webDAV: .cloud(.webDAV(.standard))
            case .nearby(let endpoint): endpoint.transport == .smb ? .smb : .sftp
            }
        }

        @MainActor func apply(to model: SMBConnectModel) {
            switch (self, model.connectionProtocol) {
            case (.smb(let address), .smb): model.address = address.displayAddress
            case (.sftp(let address), .sftp): model.address = address.displayAddress
            case (.smbServer(let host, let port), .smb):
                fillServer(host, port: port, in: model)
            case (.nearby(let endpoint), .smb) where endpoint.transport == .smb,
                 (.nearby(let endpoint), .sftp) where endpoint.transport == .sftp:
                fillServer(endpoint.host, port: endpoint.port, in: model)
            default: break
            }
        }

        @MainActor private func fillServer(_ host: String, port: UInt16, in model: SMBConnectModel) {
            model.shareField = ""
            model.startingFolderField = ""
            model.serverField = host
            model.portField = String(port)
        }
    }

    enum Action: Sendable { case route(Route), serverAddress }

    struct Choice {
        let action: Action
        let filter: String
        let section: String?
        let selectedRoute: Route?
    }

    private enum DisplayRow {
        case header(String)
        case route(Route)
        case pending(ConnectionWizardStyle.PendingOAuthProvider)
    }

    @MainActor
    private final class CatalogController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
        let window: NSWindow
        private let routes: [Route]
        private let pendingProviders: [ConnectionWizardStyle.PendingOAuthProvider]
        private let sections: [String]
        private let scale: CGFloat
        private let offersServerAddress: Bool

        private var selectedSection: String?
        private var displayRows: [DisplayRow] = []
        private var railButtons: [String: NSButton] = [:]

        private let searchField = NSSearchField()
        private let categoryPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        private let tableView = NSTableView()
        private let emptyLabel = NSTextField(labelWithString: "No matching providers or protocols.")
        private let noteLabel = NSTextField(labelWithString: "")
        private let alternativeButton = NSButton(title: "", target: nil, action: nil)
        private let addressButton = NSButton(title: "Use Server Address…", target: nil, action: nil)
        private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
        private let continueButton = NSButton(title: "Continue", target: nil, action: nil)

        private var continuation: CheckedContinuation<Action?, Never>?
        private var resolved = false
        private(set) var isReturningKeyFocus = false

        var currentFilter: String { searchField.stringValue }
        var currentSection: String? { selectedSection }
        var currentSelection: Action? {
            let row = tableView.selectedRow
            guard row >= 0, displayRows.indices.contains(row) else { return nil }
            if case .route(let route) = displayRows[row] { return .route(route) }
            return nil
        }

        private static func sectionSymbol(for section: String) -> String {
            switch section {
            case "All Types": "square.grid.2x2"
            case "Network Servers": "server.rack"
            case "Synced Folders": "laptopcomputer"
            case "Cloud Storage": "icloud"
            case "Object Storage": "externaldrive.connected.to.line.below"
            default: "folder"
            }
        }

        private static func capabilities(for route: Route) -> [String] {
            switch route {
            case .smb: ["SMB", "LAN / NAS"]
            case .sftp: ["SSH", "Read & Write"]
            case .nearby: ["Bonjour"]
            case .syncFolder: ["macOS Sync"]
            case .bucket(.amazon): ["S3", "Opt-In Write"]
            case .bucket(.cloudflare): ["R2", "Read & Write"]
            case .bucket: ["S3", "Read-Only"]
            case .cloud(let cloudRoute): Array(CloudConnectionWizard.ProviderCapabilities.forRoute(cloudRoute).tags.prefix(2))
            }
        }

        init(routes: [Route], selected: Route?, filter: String, section: String?,
             screen: NSScreen?, includePendingProviders: Bool) {
            self.routes = routes
            let cloudRoutes = routes.compactMap { route -> CloudConnectionChooser.Route? in
                if case .cloud(let c) = route { return c }
                return nil
            }
            self.pendingProviders = includePendingProviders
                ? ConnectionWizardStyle.pendingOAuthProviders(excluding: cloudRoutes)
                : []
            var orderedSections: [String] = []
            for route in routes where !orderedSections.contains(route.section) {
                orderedSections.append(route.section)
            }
            if !pendingProviders.isEmpty && !orderedSections.contains("Cloud Storage") {
                orderedSections.append("Cloud Storage")
            }
            self.sections = orderedSections
            self.selectedSection = section.flatMap { orderedSections.contains($0) ? $0 : nil }
            self.scale = InterfaceMetrics.scale
            self.offersServerAddress = ServerAddress.isOffered(in: routes)

            let viewport = ToolWindowChrome.initialViewport(
                size: .init(width: 780, height: 530),
                minimum: .init(width: 640, height: 420),
                scale: scale,
                screen: screen
            )
            self.window = NSWindow(
                contentRect: NSRect(origin: .zero, size: viewport.size),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            super.init()
            searchField.stringValue = filter
            buildUI(size: viewport.size)
            applyFilter(preserving: selected)
        }

        private func buildUI(size: NSSize) {
            window.title = "Add Network Connection"
            window.isReleasedWhenClosed = false

            let root = NSView(frame: NSRect(origin: .zero, size: size))
            root.translatesAutoresizingMaskIntoConstraints = false

            let heading = NSTextField(labelWithString: "Choose a connection type")
            heading.font = .systemFont(ofSize: round(15 * scale), weight: .semibold)
            heading.translatesAutoresizingMaskIntoConstraints = false

            let subtitle = NSTextField(labelWithString: "Select a category or search across servers, cloud drives, and object storage")
            subtitle.font = .systemFont(ofSize: round(11.5 * scale))
            subtitle.textColor = .secondaryLabelColor
            subtitle.lineBreakMode = .byTruncatingTail
            subtitle.translatesAutoresizingMaskIntoConstraints = false

            let headerStack = NSStackView(views: [heading, subtitle])
            headerStack.orientation = .vertical
            headerStack.alignment = .leading
            headerStack.spacing = 2
            headerStack.translatesAutoresizingMaskIntoConstraints = false

            searchField.placeholderString = "Find a provider or protocol"
            searchField.font = .systemFont(ofSize: round(12 * scale))
            searchField.delegate = self
            searchField.target = self
            searchField.action = #selector(filterChanged(_:))
            searchField.sendsSearchStringImmediately = true
            searchField.translatesAutoresizingMaskIntoConstraints = false

            categoryPopup.addItem(withTitle: "All Types")
            for section in sections { categoryPopup.addItem(withTitle: section) }
            if let selectedSection { categoryPopup.selectItem(withTitle: selectedSection) }
            else { categoryPopup.selectItem(at: 0) }
            categoryPopup.target = self
            categoryPopup.action = #selector(categoryPopupChanged(_:))
            categoryPopup.setAccessibilityIdentifier("choice-section-filter")
            categoryPopup.setAccessibilityLabel("Connection category")
            categoryPopup.translatesAutoresizingMaskIntoConstraints = false
            categoryPopup.setContentHuggingPriority(.required, for: .horizontal)
            categoryPopup.setContentCompressionResistancePriority(.required, for: .horizontal)

            let toolbarStack = NSStackView(views: [searchField, categoryPopup])
            toolbarStack.orientation = .horizontal
            toolbarStack.alignment = .centerY
            toolbarStack.spacing = 10
            toolbarStack.translatesAutoresizingMaskIntoConstraints = false

            // Left DBeaver-style Category Rail
            let railContainer = NSVisualEffectView()
            ConnectionWizardStyle.styleCategoryRail(railContainer)

            let railStack = NSStackView()
            railStack.orientation = .vertical
            railStack.alignment = .leading
            railStack.spacing = 4
            railStack.setAccessibilityRole(.radioGroup)
            railStack.setAccessibilityLabel("Connection categories")
            railStack.translatesAutoresizingMaskIntoConstraints = false

            let totalCount = routes.count + pendingProviders.count
            let railEntries: [(key: String, title: String, count: Int)] =
                [("All Types", "All Types", totalCount)] + sections.map { sec in
                    let c = routes.filter { $0.section == sec }.count
                        + (sec == "Cloud Storage" ? pendingProviders.count : 0)
                    return (sec, sec, c)
                }
            let railWidth: CGFloat = min(230, max(195, round(208 * min(scale, 1.15))))
            for entry in railEntries {
                let button = NSButton(title: " \(entry.title) (\(entry.count))", target: self, action: #selector(selectRailCategory(_:)))
                button.bezelStyle = .recessed
                button.isBordered = false
                button.wantsLayer = true
                button.layer?.cornerRadius = 7
                button.alignment = .left
                button.font = .systemFont(ofSize: 12, weight: .medium)
                if let img = NSImage(systemSymbolName: Self.sectionSymbol(for: entry.key), accessibilityDescription: entry.title) {
                    button.image = img
                    button.imagePosition = .imageLeading
                }
                button.identifier = NSUserInterfaceItemIdentifier(entry.key)
                button.translatesAutoresizingMaskIntoConstraints = false
                button.widthAnchor.constraint(equalToConstant: railWidth - 14).isActive = true
                button.heightAnchor.constraint(equalToConstant: 28).isActive = true
                railButtons[entry.key] = button
                railStack.addArrangedSubview(button)
            }
            railContainer.addSubview(railStack)

            // Right Provider Table
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("provider"))
            column.resizingMask = .autoresizingMask
            tableView.addTableColumn(column)
            tableView.headerView = nil
            tableView.floatsGroupRows = false
            tableView.rowHeight = scale >= 1.4 ? 54 : 56
            tableView.intercellSpacing = NSSize(width: 0, height: 2)
            tableView.backgroundColor = .clear
            tableView.style = .inset
            tableView.dataSource = self
            tableView.delegate = self
            tableView.target = self
            tableView.doubleAction = #selector(confirmSelection)
            tableView.setAccessibilityLabel("Connection types")

            let scroll = NSScrollView()
            scroll.documentView = tableView
            scroll.hasVerticalScroller = true
            scroll.drawsBackground = false
            scroll.borderType = .bezelBorder
            scroll.wantsLayer = true
            scroll.layer?.cornerRadius = 10
            scroll.translatesAutoresizingMaskIntoConstraints = false

            emptyLabel.font = .systemFont(ofSize: 12.5)
            emptyLabel.textColor = .secondaryLabelColor
            emptyLabel.alignment = .center
            emptyLabel.isHidden = true
            emptyLabel.setAccessibilityIdentifier("choice-filter-no-results")
            emptyLabel.translatesAutoresizingMaskIntoConstraints = false

            noteLabel.font = .systemFont(ofSize: 11.5)
            noteLabel.textColor = .secondaryLabelColor
            noteLabel.lineBreakMode = .byWordWrapping
            noteLabel.maximumNumberOfLines = 2
            noteLabel.translatesAutoresizingMaskIntoConstraints = false

            let divider = NSBox()
            divider.boxType = .separator
            divider.translatesAutoresizingMaskIntoConstraints = false

            addressButton.target = self
            addressButton.action = #selector(chooseServerAddress)
            addressButton.bezelStyle = .rounded
            addressButton.isHidden = !offersServerAddress
            addressButton.isEnabled = offersServerAddress
            addressButton.setAccessibilityIdentifier("network-connection-use-address")

            alternativeButton.target = self
            alternativeButton.action = #selector(chooseAlternative)
            alternativeButton.bezelStyle = .rounded
            alternativeButton.isHidden = true

            cancelButton.target = self
            cancelButton.action = #selector(cancelSheet)
            cancelButton.keyEquivalent = "\u{1b}"
            cancelButton.bezelStyle = .rounded

            continueButton.target = self
            continueButton.action = #selector(confirmSelection)
            continueButton.keyEquivalent = "\r"
            continueButton.bezelStyle = .rounded
            continueButton.setAccessibilityIdentifier("network-connection-continue")

            let footer = NSStackView(views: [addressButton, alternativeButton, NSView(), cancelButton, continueButton])
            footer.orientation = .horizontal
            footer.spacing = 8
            footer.translatesAutoresizingMaskIntoConstraints = false

            root.addSubview(headerStack)
            root.addSubview(toolbarStack)
            root.addSubview(railContainer)
            root.addSubview(scroll)
            root.addSubview(emptyLabel)
            root.addSubview(noteLabel)
            root.addSubview(divider)
            root.addSubview(footer)
            window.contentView = root

            NSLayoutConstraint.activate([
                root.widthAnchor.constraint(equalToConstant: size.width),
                root.heightAnchor.constraint(equalToConstant: size.height),

                headerStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
                headerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                headerStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

                toolbarStack.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 10),
                toolbarStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                toolbarStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

                railContainer.topAnchor.constraint(equalTo: toolbarStack.bottomAnchor, constant: 12),
                railContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                railContainer.widthAnchor.constraint(equalToConstant: railWidth),
                railContainer.bottomAnchor.constraint(equalTo: noteLabel.topAnchor, constant: -10),

                railStack.topAnchor.constraint(equalTo: railContainer.topAnchor, constant: 8),
                railStack.leadingAnchor.constraint(equalTo: railContainer.leadingAnchor, constant: 7),
                railStack.trailingAnchor.constraint(equalTo: railContainer.trailingAnchor, constant: -7),

                scroll.topAnchor.constraint(equalTo: railContainer.topAnchor),
                scroll.leadingAnchor.constraint(equalTo: railContainer.trailingAnchor, constant: 12),
                scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
                scroll.bottomAnchor.constraint(equalTo: railContainer.bottomAnchor),

                emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
                emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
                emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: scroll.leadingAnchor, constant: 16),
                emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: scroll.trailingAnchor, constant: -16),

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
            syncRailSelection()
        }

        private func syncRailSelection() {
            let activeKey = selectedSection ?? "All Types"
            for (key, button) in railButtons {
                ConnectionWizardStyle.styleCategoryButton(button, active: key == activeKey)
            }
        }

        @objc private func selectRailCategory(_ sender: NSButton) {
            guard let key = sender.identifier?.rawValue else { return }
            selectedSection = key == "All Types" ? nil : key
            if let selectedSection { categoryPopup.selectItem(withTitle: selectedSection) }
            else { categoryPopup.selectItem(at: 0) }
            syncRailSelection()
            applyFilter(preserving: selectedRoute)
        }

        @objc private func categoryPopupChanged(_ sender: NSPopUpButton) {
            selectedSection = sender.indexOfSelectedItem <= 0 ? nil : sender.titleOfSelectedItem
            syncRailSelection()
            applyFilter(preserving: selectedRoute)
        }

        @objc private func filterChanged(_ sender: NSSearchField) {
            applyFilter(preserving: selectedRoute)
        }

        func controlTextDidChange(_ obj: Notification) {
            applyFilter(preserving: selectedRoute)
        }

        private var selectedRoute: Route? {
            let row = tableView.selectedRow
            guard row >= 0, displayRows.indices.contains(row) else { return nil }
            if case .route(let r) = displayRows[row] { return r }
            return nil
        }

        private func matches(_ route: Route, tokens: [String]) -> Bool {
            guard !tokens.isEmpty else { return true }
            let haystack = ([route.title, route.detail, route.section] + route.searchTerms).joined(separator: " ")
            return tokens.allSatisfy { haystack.localizedCaseInsensitiveContains($0) }
        }

        private func matches(_ pending: ConnectionWizardStyle.PendingOAuthProvider, tokens: [String]) -> Bool {
            guard !tokens.isEmpty else { return true }
            let haystack = [pending.title, pending.detail, "Cloud Storage", "OAuth"].joined(separator: " ")
            return tokens.allSatisfy { haystack.localizedCaseInsensitiveContains($0) }
        }

        private func applyFilter(preserving preferred: Route?) {
            let tokens = searchField.stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: \.isWhitespace)
                .map(String.init)
            let showHeaders = selectedSection == nil

            var built: [DisplayRow] = []
            let activeSections = selectedSection.map { [$0] } ?? sections
            for sec in activeSections {
                let secRoutes = routes.filter { $0.section == sec && matches($0, tokens: tokens) }
                let secPending = sec == "Cloud Storage"
                    ? pendingProviders.filter { matches($0, tokens: tokens) }
                    : []
                guard !secRoutes.isEmpty || !secPending.isEmpty else { continue }
                if showHeaders { built.append(.header(sec)) }
                built += secRoutes.map(DisplayRow.route)
                built += secPending.map(DisplayRow.pending)
            }
            displayRows = built
            tableView.reloadData()
            emptyLabel.isHidden = !displayRows.isEmpty

            let selectableIndex: Int? = preferred.flatMap { target in
                displayRows.firstIndex {
                    if case .route(let r) = $0 { return r == target }
                    return false
                }
            } ?? displayRows.firstIndex {
                if case .header = $0 { return false }
                return true
            }
            if let index = selectableIndex {
                tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                tableView.scrollRowToVisible(index)
            } else {
                tableView.deselectAll(nil)
            }
            syncFooter()
        }

        private func syncFooter() {
            let row = tableView.selectedRow
            guard row >= 0, displayRows.indices.contains(row) else {
                continueButton.isEnabled = false
                continueButton.title = "Continue"
                alternativeButton.isHidden = true
                noteLabel.stringValue = displayRows.isEmpty ? "No matching providers or protocols." : ""
                return
            }
            switch displayRows[row] {
            case .route(let route):
                continueButton.isEnabled = true
                continueButton.title = route.confirmationTitle ?? "Continue"
                alternativeButton.isHidden = true
                noteLabel.stringValue = route.detail
            case .pending(let pending):
                continueButton.isEnabled = false
                continueButton.title = "Unavailable in This Build"
                noteLabel.stringValue = pending.disclaimer
                if let altRoute = pending.alternativeRoute,
                   routes.contains(.cloud(altRoute)),
                   let altTitle = pending.alternativeTitle {
                    alternativeButton.title = altTitle
                    alternativeButton.isHidden = false
                } else {
                    alternativeButton.isHidden = true
                }
            case .header:
                continueButton.isEnabled = false
                continueButton.title = "Continue"
                alternativeButton.isHidden = true
                noteLabel.stringValue = ""
            }
        }

        // MARK: - NSTableViewDataSource / Delegate

        func numberOfRows(in tableView: NSTableView) -> Int { displayRows.count }

        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
            guard displayRows.indices.contains(row) else { return false }
            if case .header = displayRows[row] { return true }
            return false
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            guard displayRows.indices.contains(row) else { return false }
            if case .header = displayRows[row] { return false }
            return true
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard displayRows.indices.contains(row) else { return tableView.rowHeight }
            if case .header = displayRows[row] { return 24 }
            return tableView.rowHeight
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard displayRows.indices.contains(row) else { return nil }
            switch displayRows[row] {
            case .header(let title):
                let cell = NSTableCellView()
                let label = NSTextField(labelWithString: title)
                label.font = .systemFont(ofSize: 11, weight: .semibold)
                label.textColor = .secondaryLabelColor
                label.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(label)
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                    label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
                return cell
            case .route(let route):
                return makeProviderCell(
                    title: route.title,
                    detail: route.detail,
                    icon: route.icon,
                    tags: scale >= 1.4 ? [] : Self.capabilities(for: route),
                    subdued: false
                )
            case .pending(let pending):
                return makeProviderCell(
                    title: pending.title,
                    detail: pending.detail,
                    icon: pending.icon(maximumSize: 18),
                    tags: ["Coming Soon"],
                    subdued: true
                )
            }
        }

        private func makeProviderCell(title: String, detail: String, icon: NSImage?,
                                      tags: [String], subdued: Bool) -> NSTableCellView {
            let cell = NSTableCellView()
            let iconView = NSImageView()
            iconView.image = icon
            iconView.imageScaling = .scaleProportionallyUpOrDown
            iconView.alphaValue = subdued ? 0.55 : 1
            iconView.translatesAutoresizingMaskIntoConstraints = false

            let titleField = NSTextField(labelWithString: title)
            titleField.font = .systemFont(ofSize: 13, weight: .semibold)
            titleField.textColor = subdued ? .secondaryLabelColor : .labelColor
            titleField.lineBreakMode = .byTruncatingTail
            titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            cell.textField = titleField

            let topViews: [NSView]
            if tags.isEmpty {
                topViews = [titleField]
            } else {
                let badgeStack = NSStackView(views: tags.map { ConnectionWizardStyle.makeMonochromeTag($0, subdued: subdued) })
                badgeStack.orientation = .horizontal
                badgeStack.spacing = 4
                badgeStack.setContentHuggingPriority(.required, for: .horizontal)
                badgeStack.setContentCompressionResistancePriority(.required, for: .horizontal)
                topViews = [titleField, NSView(), badgeStack]
            }
            let topRow = NSStackView(views: topViews)
            topRow.orientation = .horizontal
            topRow.alignment = .centerY
            topRow.spacing = 6

            let detailField = NSTextField(labelWithString: detail)
            detailField.font = .systemFont(ofSize: 11)
            detailField.textColor = subdued ? .tertiaryLabelColor : .secondaryLabelColor
            detailField.lineBreakMode = .byTruncatingTail

            let textStack = NSStackView(views: [topRow, detailField])
            textStack.orientation = .vertical
            textStack.alignment = .leading
            textStack.spacing = 2
            textStack.translatesAutoresizingMaskIntoConstraints = false

            cell.addSubview(iconView)
            cell.addSubview(textStack)
            NSLayoutConstraint.activate([
                iconView.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                iconView.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iconView.widthAnchor.constraint(equalToConstant: 22),
                iconView.heightAnchor.constraint(equalToConstant: 22),

                textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
                textStack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
                textStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                topRow.widthAnchor.constraint(equalTo: textStack.widthAnchor),
            ])
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            syncFooter()
        }

        func choose(in parent: NSWindow, allowingControlledVerification: Bool) async -> Action? {
            guard allowingControlledVerification || parent.isKeyWindow else { return nil }
            return await withCheckedContinuation { continuation in
                self.continuation = continuation
                self.resolved = false
                parent.beginSheet(window) { [weak self] _ in
                    guard let self else { return }
                    self.isReturningKeyFocus = true
                    if !self.resolved {
                        self.resolved = true
                        self.continuation?.resume(returning: nil)
                        self.continuation = nil
                    }
                }
                window.makeFirstResponder(tableView)
            }
        }

        @objc private func confirmSelection() {
            guard let action = currentSelection else { return }
            finish(with: action)
        }

        @objc private func chooseServerAddress() {
            guard offersServerAddress else { return }
            finish(with: .serverAddress)
        }

        @objc private func chooseAlternative() {
            let row = tableView.selectedRow
            guard row >= 0, displayRows.indices.contains(row),
                  case .pending(let pending) = displayRows[row],
                  let altRoute = pending.alternativeRoute,
                  routes.contains(.cloud(altRoute)) else { return }
            finish(with: .route(.cloud(altRoute)))
        }

        @objc private func cancelSheet() {
            finish(with: nil)
        }

        private func finish(with action: Action?) {
            guard !resolved else { return }
            resolved = true
            let pending = continuation
            continuation = nil
            window.sheetParent?.endSheet(window, returnCode: action == nil ? .cancel : .OK)
            pending?.resume(returning: action)
        }

        #if DEBUG
        var contentForVerification: NSView? { window.contentView }

        func captureForVerification(to url: URL, appearance: NSAppearance.Name) async throws {
            window.appearance = NSAppearance(named: appearance)
            window.layoutIfNeeded()
            guard let content = window.contentView else { return }
            content.layoutSubtreeIfNeeded()
            let bounds = content.bounds
            guard let rep = content.bitmapImageRepForCachingDisplay(in: bounds) else { return }
            content.cacheDisplay(in: bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else { return }
            try png.write(to: url, options: .atomic)
        }
        #endif
    }

    private let sheet: CatalogController

    init(routes: [Route], selected: Route? = nil, filter: String = "", section: String? = nil,
         screen: NSScreen? = nil, includePendingProviders: Bool = false) {
        sheet = CatalogController(
            routes: routes,
            selected: selected,
            filter: filter,
            section: section,
            screen: screen,
            includePendingProviders: includePendingProviders
        )
    }

    func choose(in window: NSWindow, allowingControlledVerification: Bool = false) async -> Choice? {
        guard let action = await sheet.choose(in: window, allowingControlledVerification: allowingControlledVerification) else { return nil }
        if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        let selectedRoute: Route? = if case .route(let route)? = sheet.currentSelection { route } else { nil }
        return .init(action: action, filter: sheet.currentFilter, section: sheet.currentSection, selectedRoute: selectedRoute)
    }

    static func enterServerAddress(in window: NSWindow, routes: [Route]) async -> ServerAddress? {
        let prompt = NativeTextInputSheet(title: "Use a Server Address", confirmTitle: "Continue",
            message: "Paste an SMB, SFTP or HTTPS WebDAV address. If your SMB address has no share, enter one in the next step.",
            initial: "", fieldLabel: "Server address", hint: "smb://server, sftp://server/folder or https://server/webdav/",
            cancelTitle: "Back") { value in
                if value.isEmpty { return "Enter an smb://, sftp:// or https:// address." }
                return ServerAddress(value, routes: routes) == nil ? "Enter a supported server address without sign-in details." : nil
            }
        let value = await prompt.choose(in: window)
        if !Task.isCancelled, prompt.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        return value.flatMap { ServerAddress($0, routes: routes) }
    }

    #if DEBUG
    func hasRestoredCatalog(for filter: String, section: String) -> Bool {
        guard let content = sheet.contentForVerification else { return false }
        let views = UIVerification.viewTree(from: content)
        let field = views.compactMap { $0 as? NSSearchField }.first
        let table = views.compactMap { $0 as? NSTableView }.first
        let primary = views.compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "network-connection-continue" }
        let category = views.compactMap { $0 as? NSPopUpButton }.first
        return sheet.currentFilter == filter && field?.stringValue == filter && sheet.currentSection == section
            && category?.titleOfSelectedItem == section && table?.numberOfRows == 1 && table?.selectedRow == 0
            && primary?.title == "Open Drive" && primary?.isEnabled == true
    }

    func verifyCatalog(routes: [Route], capture: URL, lightCapture: URL) async throws {
        guard let content = sheet.contentForVerification else { throw UIVerification.Failure(message: "Missing connection catalog") }
        let views = UIVerification.viewTree(from: content)
        guard let table = views.compactMap({ $0 as? NSTableView }).first,
              let filter = views.compactMap({ $0 as? NSSearchField }).first,
              let empty = views.compactMap({ $0 as? NSTextField }).first(where: { $0.accessibilityIdentifier() == "choice-filter-no-results" }),
              let primary = views.compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityIdentifier() == "network-connection-continue" }),
              let action = filter.action else { throw UIVerification.Failure(message: "Missing connection catalog controls") }
        let sections = Set(routes.map(\.section))
        try UIVerification.require(table.numberOfRows == routes.count + sections.count && routes.allSatisfy { $0.icon != nil },
            "Catalog omitted a section, route, or icon")
        guard let category = views.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityIdentifier() == "choice-section-filter" }),
              let selectCategory = category.action else { throw UIVerification.Failure(message: "Missing connection category filter") }
        try UIVerification.require(Set(category.itemTitles.dropFirst()) == sections && category.titleOfSelectedItem == "All Types",
            "The connection category picker omitted a section")
        category.selectItem(withTitle: "Synced Folders")
        try UIVerification.require(NSApp.sendAction(selectCategory, to: category.target, from: category)
            && sheet.currentSection == "Synced Folders" && table.numberOfRows == routes.filter { $0.section == "Synced Folders" }.count,
            "Selecting the synced category left unrelated options visible")
        filter.stringValue = "iCloud"
        try UIVerification.require(NSApp.sendAction(action, to: filter.target, from: filter)
            && table.numberOfRows == 1 && table.selectedRow == 0 && primary.isEnabled && primary.title == "Open Drive",
            "Search and connection category did not combine")
        category.selectItem(at: 0)
        try UIVerification.require(NSApp.sendAction(selectCategory, to: category.target, from: category)
            && sheet.currentFilter == "iCloud" && sheet.currentSection == nil,
            "Changing category did not preserve the search")
        filter.stringValue = ""
        _ = NSApp.sendAction(action, to: filter.target, from: filter)
        filter.stringValue = "iCloud"
        try UIVerification.require(NSApp.sendAction(action, to: filter.target, from: filter)
            && table.numberOfRows == 2 && table.selectedRow == 1 && primary.isEnabled && primary.title == "Open Drive",
            "Search did not offer iCloud Drive past its section heading")
        let syncedRoutes = SyncFolder.allCases.map(Route.syncFolder)
            + MacSyncedCloudDrive.allCases.map { Route.cloud(.syncedDrive($0)) }
        for route in syncedRoutes {
            filter.stringValue = route.title
            try UIVerification.require(NSApp.sendAction(action, to: filter.target, from: filter)
                && routes.contains(route) && route.section == "Synced Folders", "The synced-folder search could not start")
            guard let match = (0..<table.numberOfRows).first(where: { row in
                guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) else { return false }
                return UIVerification.viewTree(from: cell).contains { ($0 as? NSTextField)?.stringValue == route.title }
            }) else { throw UIVerification.Failure(message: "Search did not find \(route.title)") }
            table.selectRowIndexes(.init(integer: match), byExtendingSelection: false)
            guard case .route(let selected)? = sheet.currentSelection else {
                throw UIVerification.Failure(message: "Selecting the provider lost the route")
            }
            try UIVerification.require(selected == route && primary.isEnabled && primary.title == route.confirmationTitle,
                "The selected provider did not offer the synced-folder chooser")
        }
        let webDAV = routes.filter { route in
            guard case .cloud(.webDAV) = route else { return false }
            return true
        }
        if !webDAV.isEmpty {
            filter.stringValue = "webdav https"
            try UIVerification.require(NSApp.sendAction(action, to: filter.target, from: filter)
                && table.numberOfRows == webDAV.count + Set(webDAV.map(\.section)).count
                && table.selectedRow == 1 && primary.isEnabled,
                "The protocol search did not include every available WebDAV preset")
        }
        if routes.contains(.smb) {
            filter.stringValue = "Samba"
            try UIVerification.require(NSApp.sendAction(action, to: filter.target, from: filter)
                && table.numberOfRows == 2 && table.selectedRow == 1 && primary.isEnabled,
                "Searching for Samba did not offer SMB")
        }
        if routes.contains(.nearby) {
            filter.stringValue = "Bonjour"
            try UIVerification.require(NSApp.sendAction(action, to: filter.target, from: filter)
                && table.numberOfRows == 2 && table.selectedRow == 1 && primary.title == "Find Servers…" && primary.isEnabled,
                "The catalog did not expose the explicit Nearby Servers action")
        }
        if routes.contains(.cloud(.webDAV(.kDrive))) {
            filter.stringValue = "kSuite WebDAV"
            try UIVerification.require(NSApp.sendAction(action, to: filter.target, from: filter)
                && table.numberOfRows == 2 && table.selectedRow == 1 && primary.isEnabled,
                "Searching for kSuite did not offer the read-only Infomaniak kDrive connection")
        }
        if routes.contains(.cloud(.webDAV(.synology))) {
            filter.stringValue = "DSM 5006"
            try UIVerification.require(NSApp.sendAction(action, to: filter.target, from: filter)
                && table.numberOfRows == 2 && table.selectedRow == 1 && primary.isEnabled,
                "Searching for DSM and the HTTPS port did not offer Synology NAS")
        }
        let readOnlyPresets = routes.filter { $0.detail.hasPrefix("Read-only") }
        if !readOnlyPresets.isEmpty {
            filter.stringValue = "read-only"
            try UIVerification.require(NSApp.sendAction(action, to: filter.target, from: filter)
                && table.numberOfRows >= readOnlyPresets.count + Set(readOnlyPresets.map(\.section)).count,
                "The catalog did not make its read-only options discoverable")
        }
        filter.stringValue = "absent generated provider"
        _ = NSApp.sendAction(action, to: filter.target, from: filter)
        try UIVerification.require(table.numberOfRows == 0 && !primary.isEnabled && !empty.isHidden,
            "An empty catalog search did not explain why Continue is unavailable")
        let address = views.compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "network-connection-use-address" }
        try UIVerification.require((address?.isEnabled == true) == ServerAddress.isOffered(in: routes),
            "The server address shortcut is unavailable without a selected provider")
        filter.stringValue = ""
        _ = NSApp.sendAction(action, to: filter.target, from: filter)
        try UIVerification.require(table.numberOfRows == routes.count + sections.count && empty.isHidden && primary.isEnabled,
            "Clearing the filter did not restore the connection catalog")
        try await sheet.captureForVerification(to: capture, appearance: .darkAqua)
        try await sheet.captureForVerification(to: lightCapture, appearance: .aqua)
        if routes.contains(.cloud(.webDAV(.koofr))) {
            filter.stringValue = "Koofr"
            try UIVerification.require(NSApp.sendAction(action, to: filter.target, from: filter) && table.numberOfRows == 2,
                "Koofr was not visible in the filtered catalog")
            let target = capture.deletingLastPathComponent().appendingPathComponent("network-koofr.png")
            try await sheet.captureForVerification(to: target, appearance: .darkAqua)
        }
    }

    func verifyEnlargedCatalog(selected: Route, capture: URL) async throws {
        try await sheet.captureForVerification(to: capture, appearance: .aqua)
        guard let content = sheet.contentForVerification else {
            throw UIVerification.Failure(message: "Missing enlarged connection catalog")
        }
        let views = UIVerification.viewTree(from: content)
        guard let table = views.compactMap({ $0 as? NSTableView }).first,
              let scroll = table.enclosingScrollView,
              let filter = views.compactMap({ $0 as? NSSearchField }).first,
              let category = views.compactMap({ $0 as? NSPopUpButton }).first,
              let primary = views.compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityIdentifier() == "network-connection-continue" }),
              table.selectedRow >= 0,
              let cell = table.view(atColumn: 0, row: table.selectedRow, makeIfNecessary: false) as? NSTableCellView else {
            throw UIVerification.Failure(message: "Enlarged catalog did not show its selected provider and controls")
        }
        let detail = UIVerification.viewTree(from: cell).compactMap { $0 as? NSTextField }.first { $0.stringValue == selected.detail }
        let viewport = scroll.documentVisibleRect.insetBy(dx: 0, dy: -1)
        let selectedRow = table.rect(ofRow: table.selectedRow)
        try UIVerification.require(table.rowHeight == 54 && filter.font?.pointSize == 18
            && scroll.documentVisibleRect.height >= 3 * table.rowHeight && cell.textField?.stringValue == selected.title,
            "Enlarged catalog did not retain scaled rows, search and the selected provider")
        try UIVerification.require(!table.floatsGroupRows && selectedRow.minY >= viewport.minY && selectedRow.maxY <= viewport.maxY,
            "Enlarged catalog did not fully reveal its selected provider")
        try UIVerification.require([filter, category, primary].allSatisfy {
            !$0.isHiddenOrHasHiddenAncestor && content.bounds.contains(content.convert($0.bounds, from: $0))
                && $0.frame.width >= $0.intrinsicContentSize.width
        } && primary.isEnabled, "Enlarged catalog clipped its search, category or confirmation control")
        try UIVerification.require(detail.map { $0.frame.width >= $0.intrinsicContentSize.width - 1 } == true,
            "Enlarged catalog clipped the selected provider's connection details")
    }
    #endif
}

@MainActor extension BrowserViewController {
    var canAddNetworkConnection: Bool { canOpenCloudFolder && !operationCoordinator.drives.isBusy }

    @objc func addNetworkConnection(_ sender: Any?) {
        chooseNetworkConnection()
    }

    func chooseNetworkConnection(selected: NetworkConnectionWizard.Route? = nil, filter: String = "", section: String? = nil) {
        let controlled = isControlledVerification
        guard canAddNetworkConnection, let window = viewIfLoaded?.window, controlled || window.isKeyWindow else { return }
        let tab = activeID, visit = locationVisitID
        Task { [weak self, weak window] in
            guard let self, let window else { return }
            @MainActor func isCurrent() -> Bool {
                !Task.isCancelled && viewIfLoaded?.window === window && (controlled || window.isKeyWindow)
                    && activeID == tab && locationVisitID == visit && canAddNetworkConnection
            }
            guard isCurrent() else { return }
            let routes = NetworkConnectionWizard.available(in: self)
            let wizard = NetworkConnectionWizard(routes: routes, selected: selected, filter: filter, section: section,
                screen: window.screen, includePendingProviders: !controlled)
            guard let choice = await wizard.choose(in: window, allowingControlledVerification: controlled), isCurrent() else { return }
            let route: NetworkConnectionWizard.Route
            let address: NetworkConnectionWizard.ServerAddress?
            switch choice.action {
            case .route(.nearby):
                let transports = NetworkConnectionWizard.nearbyTransports(in: routes)
                let endpoint = await NearbyServerSetup.choose(in: window, transports: transports, whileCurrent: isCurrent)
                guard isCurrent() else { return }
                guard let endpoint else {
                    chooseNetworkConnection(selected: .nearby, filter: choice.filter, section: choice.section)
                    return
                }
                let entered = NetworkConnectionWizard.ServerAddress.nearby(endpoint)
                route = entered.route; address = entered
            case .route(let chosen): route = chosen; address = nil
            case .serverAddress:
                let entered = await NetworkConnectionWizard.enterServerAddress(in: window, routes: routes)
                guard isCurrent() else { return }
                guard let entered else {
                    chooseNetworkConnection(selected: choice.selectedRoute, filter: choice.filter, section: choice.section)
                    return
                }
                route = entered.route; address = entered
            }
            guard NetworkConnectionWizard.available(in: self).contains(route) else { return }
            route.configure(in: self, setup: NetworkConnectionSetup(route: route, browser: self, parent: window,
                catalogFilter: choice.filter, catalogSection: choice.section, serverAddress: address))
        }
    }

    @objc func toggleEmptyNetworkStorage(_ sender: Any?) {
        guard showsComputerVolumes, !isBrowserSuspended else { return }
        settings.showsEmptyNetworkStorage.toggle()
    }
}

/// Continuation of the catalog in one concrete connection form, bound to the
/// originating browser visit. An optional address only pre-fills display fields.
@MainActor final class NetworkConnectionSetup {
    static let expiredMessage = "The original tab changed. Close this window and add the connection again."

    let route: NetworkConnectionWizard.Route
    let serverAddress: NetworkConnectionWizard.ServerAddress?
    private weak var browser: BrowserViewController?
    private weak var parent: NSWindow?
    private weak var nickname: NSTextField?
    private let tab: UUID
    private let visit: UUID
    private let catalogFilter: String
    private let catalogSection: String?
    private(set) var returnsFromFolderPicker = false
    let serverOrigin: SavedServerClickTarget

    init(route: NetworkConnectionWizard.Route, browser: BrowserViewController, parent: NSWindow, catalogFilter: String = "",
         catalogSection: String? = nil,
         serverAddress: NetworkConnectionWizard.ServerAddress? = nil) {
        self.route = route
        self.serverAddress = serverAddress?.route == route ? serverAddress : nil
        self.browser = browser
        self.parent = parent
        self.catalogFilter = catalogFilter
        self.catalogSection = catalogSection
        tab = browser.activeID
        visit = browser.locationVisitID
        serverOrigin = .init(tabID: browser.activeID, visitID: browser.sessionID)
    }

    func isCurrent(in candidate: BrowserViewController) -> Bool {
        guard let parent, browser === candidate, candidate.viewIfLoaded?.window === parent, parent.isVisible else { return false }
        return candidate.activeID == tab && candidate.locationVisitID == visit && candidate.canAddNetworkConnection
    }

    func nicknameRow(rememberedWithConnection: Bool = false) -> NSView {
        let field = NSTextField(string: "")
        field.placeholderString = rememberedWithConnection ? "Optional connection name" : "Optional, for this tab"
        field.setAccessibilityLabel("Connection nickname")
        field.setAccessibilityIdentifier("network-connection-nickname")
        field.toolTip = rememberedWithConnection
            ? "Shown in Traverse and kept when you save this connection in Keychain."
            : "Shown while this connection is open in Traverse."
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 175).isActive = true
        nickname = field
        return stack([NSTextField(labelWithString: "Name"), field], orientation: .horizontal)
    }

    var enteredNickname: String? {
        nickname?.validateEditing()
        return ConnectionNickname.normalized(nickname?.stringValue)
    }

    func showNickname(_ visible: Bool, editable: Bool) {
        nickname?.superview?.isHidden = !visible
        nickname?.isEnabled = editable
    }

    func configureFolderPicker(_ picker: NSOpenPanel, remember: NSButton?) {
        switch route {
        case .cloud(.syncedDrive), .cloud(.syncedFolder), .syncFolder: break
        default: return
        }
        picker.title = "Open \(route.title)"
        picker.message = route.detail
        returnsFromFolderPicker = false
        let name = nicknameRow()
        nickname?.toolTip = "Shown for this folder visit in Traverse."
        let back = BrowserKeyboardButton(title: "Connections", image: symbol("chevron.left", "")) { [weak self, weak picker] in
            self?.returnsFromFolderPicker = true
            picker?.cancel(nil)
        }
        back.setAccessibilityIdentifier("network-connection-folder-back")
        let controls = stack([name] + (remember.map { [$0] } ?? []) + [back], orientation: .vertical, spacing: 8)
        controls.alignment = .leading
        picker.accessoryView = controls
        picker.isAccessoryViewDisclosed = true
    }

    func returnFromFolderPicker(in candidate: BrowserViewController, fromTraverse: Bool = false) {
        guard returnsFromFolderPicker || fromTraverse, let parent, isCurrent(in: candidate) else { return }
        returnsFromFolderPicker = false
        parent.makeKeyAndOrderFront(nil)
        candidate.chooseNetworkConnection(selected: route, filter: catalogFilter, section: catalogSection)
    }

    func nameInstalledConnection(in candidate: BrowserViewController) {
        guard let name = enteredNickname else { return }
        nameInstalledConnection(in: candidate, name: name)
    }

    func nameInstalledConnection(in candidate: BrowserViewController, name: String) {
        guard let parent, browser === candidate, candidate.viewIfLoaded?.window === parent,
              candidate.activeID != tab else { return }
        candidate.nameCurrentCloudConnection(name)
    }

    @discardableResult
    func installNavigation(in window: NSWindow, whileIdle: @escaping @MainActor () -> Bool) -> NSTitlebarAccessoryViewController {
        window.title = "Add \(route.title) Connection"
        let navigation = ConnectionWizardBackButton(setup: self, form: window, whileIdle: whileIdle)
        window.addTitlebarAccessoryViewController(navigation)
        return navigation
    }

    fileprivate func returnToCatalog(from form: NSWindow) {
        guard let browser, let parent, isCurrent(in: browser) else { NSSound.beep(); return }
        form.close()
        guard !form.isVisible, isCurrent(in: browser) else { return }
        parent.makeKeyAndOrderFront(nil)
        if case .nearby = serverAddress {
            browser.chooseNetworkConnection(selected: .nearby, filter: catalogFilter, section: catalogSection)
        } else {
            browser.chooseNetworkConnection(selected: route, filter: catalogFilter, section: catalogSection)
        }
    }
}

@MainActor private final class ConnectionWizardBackButton: NSTitlebarAccessoryViewController {
    private let setup: NetworkConnectionSetup
    private weak var form: NSWindow?
    private let whileIdle: () -> Bool

    init(setup: NetworkConnectionSetup, form: NSWindow, whileIdle: @escaping @MainActor () -> Bool) {
        self.setup = setup
        self.form = form
        self.whileIdle = whileIdle
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .left
        let button = NSButton(title: "Connections", image: symbol("chevron.left", "") ?? NSImage(),
                              target: self, action: #selector(goBack(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.imagePosition = .imageLeading
        button.setAccessibilityIdentifier("network-connection-back")
        button.setAccessibilityLabel("Back to connection types")
        button.toolTip = "Choose another connection type"
        button.sizeToFit()
        let host = NSView(frame: .init(x: 0, y: 0, width: button.frame.width + 8, height: button.frame.height + 4))
        button.setFrameOrigin(.init(x: 0, y: 2))
        host.addSubview(button)
        view = host
    }

    required init?(coder: NSCoder) { nil }

    @objc private func goBack(_ sender: Any?) {
        guard let form, form.isKeyWindow, form.attachedSheet == nil, whileIdle() else { NSSound.beep(); return }
        setup.returnToCatalog(from: form)
    }
}
