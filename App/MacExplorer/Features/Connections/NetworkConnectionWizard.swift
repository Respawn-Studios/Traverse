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

    private let sheet: NativeChoiceSheet<Action>

    struct Choice {
        let action: Action
        let filter: String
        let section: String?
        let selectedRoute: Route?
    }

    init(routes: [Route], selected: Route? = nil, filter: String = "", section: String? = nil, screen: NSScreen? = nil) {
        let address: NativeChoiceSheet<Action>.Button? = ServerAddress.isOffered(in: routes)
            ? .init(title: "Use Server Address…", identifier: "network-connection-use-address", fixedValue: .serverAddress) { value, _ in value }
            : nil
        let viewport = ToolWindowChrome.initialViewport(size: .init(width: 560, height: 455), minimum: .init(width: 440, height: 300),
            scale: InterfaceMetrics.scale, screen: screen)
        sheet = .init(title: "Add Network Connection", heading: "Choose a connection type",
            rows: routes.map { route in
                .init(title: route.title, detail: route.detail, value: .route(route),
                    confirmationTitle: route.confirmationTitle,
                    icon: route.icon, section: route.section, searchTerms: route.searchTerms)
            },
            primary: .init(title: "Continue", identifier: "network-connection-continue") { value, _ in value }, alternate: address,
            initialSelection: selected.flatMap { routes.firstIndex(of: $0) } ?? 0,
            filterPrompt: "Find a provider or protocol", initialFilter: filter,
            sectionFilter: .init(allTitle: "All Types", accessibilityLabel: "Connection category", initialSection: section),
            size: viewport.size)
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
            let wizard = NetworkConnectionWizard(routes: routes, selected: selected, filter: filter, section: section, screen: window.screen)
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
