import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) import LocalStorage

extension MacSyncedCloudDrive {
    var name: String {
        switch self {
        case .iCloud: "iCloud Drive"
        case .googleDrive: "Google Drive for desktop"
        case .googleDriveMirror: "Google Drive Mirror"
        case .oneDrive: "OneDrive on this Mac"
        case .dropboxDrive: "Dropbox on this Mac"
        case .boxDrive: "Box Drive"
        }
    }

    var detail: String {
        switch self {
        case .iCloud: "Open the iCloud Drive set up on this Mac. macOS manages sync."
        case .googleDrive: "Open the drive set up by Google Drive for desktop."
        case .googleDriveMirror: "Choose the My Drive mirror configured on this Mac."
        case .oneDrive: "Open your personal or work drive set up by OneDrive."
        case .dropboxDrive: "Open a Dropbox location managed by the Dropbox app on this Mac."
        case .boxDrive: "Open the Box location set up by Box Drive on this Mac."
        }
    }

    var icon: String {
        switch self {
        case .iCloud: "icloud"
        case .googleDrive, .googleDriveMirror: "externaldrive"
        case .oneDrive: "cloud.fill"
        case .dropboxDrive: "tray.full"
        case .boxDrive: "shippingbox"
        }
    }

    func pickerDirectory(in home: URL) -> URL {
        if self == .googleDriveMirror { return home }
        let library = home.appendingPathComponent("Library", isDirectory: true)
        if self == .iCloud {
            return library.appendingPathComponent("Mobile Documents", isDirectory: true)
                .appendingPathComponent("com~apple~CloudDocs", isDirectory: true)
        }
        return library.appendingPathComponent("CloudStorage", isDirectory: true)
    }

    /// A spelling constraint for a URL selected by the user. Object and scope
    /// checks are performed separately by the ordinary folder owner.
    func acceptsRoot(_ url: URL, in home: URL) -> Bool {
        guard url.isFileURL, url.host == nil || url.host == "" else { return false }
        let candidate = url.pathComponents
        if self == .googleDriveMirror {
            return candidate.first == "/" && candidate.count > 2 && candidate != home.pathComponents
                && url.path.utf8.elementsEqual(url.standardizedFileURL.path.utf8)
                && !KnownCloudLocation.contains(url) && !AutomaticMetadataPolicy.excludes(url)
        }
        let startingFolder = pickerDirectory(in: home).pathComponents
        if self == .iCloud { return candidate == startingFolder }
        guard candidate.dropLast().elementsEqual(startingFolder), let leaf = candidate.last else { return false }
        switch self {
        case .googleDrive: return Self.isNamedRoot(leaf, prefix: "GoogleDrive", separators: ["-"])
        case .oneDrive: return Self.isNamedRoot(leaf, prefix: "OneDrive", separators: ["-"])
        case .dropboxDrive: return Self.isNamedRoot(leaf, prefix: "Dropbox", separators: ["-", " - ", " – "])
        case .boxDrive: return leaf == "Box-Box"
        case .iCloud, .googleDriveMirror: return false
        }
    }

    private static func isNamedRoot(_ leaf: String, prefix: String, separators: [String]) -> Bool {
        leaf == prefix || separators.contains { separator in
            leaf.hasPrefix(prefix + separator) && leaf.count > prefix.count + separator.count
        }
    }
}

/// Routes to an open cloud tab or starts the existing provider sign-in.
@MainActor final class CloudConnectionChooser {
    enum Route: Equatable, Sendable {
        case connected(BrowserLocation), reconnect(BrowserLocation), syncedDrive(MacSyncedCloudDrive), syncedFolder
        case googleDrive, webDAV(WebDAVProvider), dropbox(DropboxAccess), oneDrive, seafile, s3Bucket, kDriveAPI, pCloudAPI, koofrAPI

        var title: String {
            switch self {
            case .connected(.googleDrive): "Open Google Drive"
            case .connected(let location): "Open " + location.displayName
            case .reconnect(.googleDrive): "Reconnect Google Drive"
            case .reconnect(.webDAV(let folder)): "Reconnect " + folder.provider.name
            case .reconnect(.dropbox): "Reconnect Dropbox"
            case .reconnect(.oneDrive): "Reconnect OneDrive"
            case .reconnect(.seafile): "Reconnect Seafile"
            case .reconnect(.s3Bucket): "Reconnect S3 Storage"
            case .reconnect: "Reconnect This Tab"
            case .syncedDrive(let drive): drive.name
            case .syncedFolder: "Custom Synced Folder"
            case .googleDrive: "Google Drive"
            case .webDAV(let provider): provider.name
            case .dropbox(.appFolder): "Dropbox App Folder"
            case .dropbox(.personalDropbox): "Personal Dropbox"
            case .oneDrive: "OneDrive Personal"
            case .seafile: "Seafile"
            case .s3Bucket: "S3-compatible Storage"
            case .kDriveAPI: "Infomaniak kDrive API"
            case .pCloudAPI: "pCloud"
            case .koofrAPI: "Koofr API"
            }
        }

        var confirmationTitle: String {
            switch self {
            case .connected(.directory): "Open Drive"
            case .connected: "Open Tab"
            case .reconnect: "Reconnect…"
            case .syncedDrive(.iCloud) where TraverseAccessPolicy.current == .localUser: "Open Drive"
            case .syncedDrive: "Choose Drive…"
            case .syncedFolder: "Choose Folder…"
            default: "Connect…"
            }
        }

        var detail: String {
            switch self {
            case .connected(.directory): "Open the synced drive on this Mac."
            case .connected: "Switch to its open tab."
            case .reconnect: "Sign in again to reopen this account in the same tab."
            case .syncedDrive(let drive): drive.detail
            case .syncedFolder: "Choose an existing sync folder on this Mac."
            case .googleDrive: "Sign in with Google to open My Drive."
            case .webDAV(.nextcloud): "Approve the connection on your Nextcloud server."
            case .webDAV(.ownCloudServer): "Use the app password from your ownCloud server."
            case .webDAV(.ownCloudInfiniteScale): "Open your Personal space with an app token."
            case .webDAV(.openCloud): "Approve in your browser or use an app token."
            case .webDAV(.pydioCells): "Browse workspaces using a personal access token."
            case .webDAV(.koofr): "Browse Koofr with an app password."
            case .webDAV(.hetznerStorageBox): "Browse a Storage Box with WebDAV enabled."
            case .webDAV(.pCloud): "Connect to your pCloud data region."
            case .webDAV(.kDrive): "Browse a kDrive that supports WebDAV."
            case .webDAV(.fastmail): "Browse My Files with a Fastmail app password."
            case .webDAV(.synology): "Browse a Synology NAS with HTTPS WebDAV enabled."
            case .webDAV(.standard): "Browse a compatible HTTPS WebDAV collection."
            case .dropbox(.appFolder): "Sign in to the folder set aside for Traverse."
            case .dropbox(.personalDropbox): "Sign in to browse your personal Dropbox."
            case .oneDrive: "Sign in with a personal Microsoft account."
            case .seafile: "Connect to your Seafile server."
            case .s3Bucket: "Browse Amazon S3, Cloudflare R2, Backblaze B2, Wasabi, DigitalOcean Spaces or a compatible server."
            case .kDriveAPI: "Open a kDrive directly using an Infomaniak API token."
            case .pCloudAPI: "Sign in to pCloud to open your own folders directly in Traverse."
            case .koofrAPI: "Browse your primary Koofr storage and download files using an app password."
            }
        }

        @MainActor func icon(maximumSize: CGFloat) -> NSImage? {
            let provider: BrowserProviderMark? = switch self {
            case .connected(let location), .reconnect(let location): BrowserProviderMark.forLocation(location)
            case .googleDrive: .googleDrive
            case .dropbox: .dropbox
            case .oneDrive: .oneDrive
            case .syncedDrive(let drive): .synced(drive)
            case .webDAV(let value): .webDAV(value)
            case .seafile: .seafile
            case .s3Bucket: .s3Storage
            case .kDriveAPI: .webDAV(.kDrive)
            case .pCloudAPI: .webDAV(.pCloud)
            case .koofrAPI: .webDAV(.koofr)
            default: nil
            }
            if let provider { return provider.image(maximumSize: maximumSize) }
            let glyph = if case .syncedFolder = self { "folder.badge.gearshape" }
                else { "cloud" }
            return symbol(glyph, title)
        }

        @MainActor @discardableResult func open(from browser: BrowserViewController) -> Bool {
            switch self {
            case .connected(.googleDrive(let folder)): return browser.focusGoogleDriveLocation(folder)
            case .connected(let root): return browser.focusCloudStorageLocation(root)
            case .reconnect(let visit):
                guard browser.location == visit, CloudConnectionChooser.currentReconnect(in: browser) == self else { return false }
                switch visit {
                case .googleDrive: browser.reconnectGoogleDrive()
                case .webDAV: ApplicationWebDAV.shared.reconnect(from: browser)
                case .dropbox: browser.reconnectDropbox(nil)
                case .oneDrive: browser.reconnectOneDrive(nil)
                case .seafile: browser.reconnectSeafile(nil)
                case .s3Bucket: ApplicationS3Bucket.shared.reconnect(from: browser)
                default: return false
                }
            case .syncedDrive(let drive): browser.openSyncedCloudDrive(drive)
            case .syncedFolder: browser.openCloudFolder(nil)
            case .googleDrive:
                guard browser.canOpenGoogleDrive else { return false }
                ApplicationGoogleDrive.shared.show(from: browser)
            case .webDAV(let provider): browser.connectWebDAV(provider)
            case .dropbox(let access): ApplicationDropbox.shared.show(from: browser, access: access)
            case .oneDrive: browser.connectOneDrive(nil)
            case .seafile: browser.connectSeafile(nil)
            case .s3Bucket: browser.connectS3Bucket(nil)
            case .kDriveAPI: ApplicationKDriveAPI.shared.show(from: browser)
            case .pCloudAPI: ApplicationPCloudAPI.shared.show(from: browser)
            case .koofrAPI: return ApplicationKoofrAPI.shared.show(from: browser)
            }
            return true
        }
    }

    struct Choice {
        let route: Route
        let title: String
        let detail: String
        let syncedDrive: MacSyncedCloudDrive?
        init(_ route: Route, title: String? = nil, detail: String? = nil, syncedDrive: MacSyncedCloudDrive? = nil) {
            self.route = route
            self.title = title ?? route.title
            self.detail = detail ?? route.detail
            self.syncedDrive = syncedDrive
        }

        @MainActor func icon(maximumSize: CGFloat) -> NSImage? {
            if let syncedDrive { return BrowserProviderMark.synced(syncedDrive).image(maximumSize: maximumSize) }
            return route.icon(maximumSize: maximumSize)
        }
    }

    private let choices: [Choice]
    private let sheet: NativeChoiceSheet<Route>
    private let initialRow: Int
    private static func offersFilter(for count: Int) -> Bool { count > 6 }

    static func available(in browser: BrowserViewController) -> [Choice] {
        let drive = browser.googleDriveLocationRows
        let openTabs = (drive + browser.cloudStorageLocationRows).compactMap { row in
            row.location.map { Choice(.connected($0), title: "Open " + row.title, detail: row.detail, syncedDrive: row.syncedDrive) }
        }
        let reconnect = currentReconnect(in: browser).map { [Choice($0)] } ?? []
        return openTabs + reconnect + newConnectionRoutes(in: browser).map { Choice($0) }
    }

    static func newConnectionRoutes(in browser: BrowserViewController) -> [Route] {
        var connections = MacSyncedCloudDrive.allCases.map(Route.syncedDrive) + [.syncedFolder]
        if ApplicationGoogleDrive.offersAccountConnection { connections.append(.googleDrive) }
        connections += ApplicationDropbox.availableModes.map(Route.dropbox)
        if ApplicationOneDrive.available { connections.append(.oneDrive) }
        if ApplicationWebDAV.available {
            connections += [.webDAV(.nextcloud), .webDAV(.ownCloudServer), .webDAV(.ownCloudInfiniteScale),
                            .webDAV(.openCloud), .webDAV(.pydioCells), .webDAV(.pCloud), .webDAV(.koofr),
                            .webDAV(.kDrive), .webDAV(.hetznerStorageBox), .webDAV(.fastmail), .webDAV(.synology), .webDAV(.standard)]
        }
        if ApplicationSeafile.available { connections.append(.seafile) }
        if ApplicationS3Bucket.available { connections.append(.s3Bucket) }
        if ApplicationKDriveAPI.available { connections.append(.kDriveAPI) }
        if ApplicationPCloudAPI.available { connections.append(.pCloudAPI) }
        if ApplicationKoofrAPI.available { connections.append(.koofrAPI) }
        return connections
    }

    private static func currentReconnect(in browser: BrowserViewController) -> Route? {
        let matches: Bool
        switch browser.location {
        case .googleDrive: matches = browser.canOpenGoogleDrive && GoogleDriveReconnectVisit(from: browser) != nil
        case .webDAV: matches = browser.canConnectWebDAV && WebDAVReconnectVisit(from: browser) != nil
        case .dropbox: matches = browser.canConnectDropbox && DropboxReconnectVisit(from: browser) != nil
        case .oneDrive: matches = browser.canConnectOneDrive && OneDriveReconnectVisit(from: browser) != nil
        case .seafile: matches = browser.canConnectSeafile && SeafileReconnectVisit(from: browser) != nil
        case .s3Bucket: matches = browser.canConnectS3Bucket && S3ReconnectVisit(from: browser) != nil
        default: matches = false
        }
        return matches ? .reconnect(browser.location) : nil
    }

    static func initialRoute(in browser: BrowserViewController, among choices: [Choice]) -> Route? {
        choices.first { choice in
            switch choice.route {
            case .reconnect(let visit): return visit == browser.location
            case .connected(let root):
                if case .googleDrive(let account) = root, case .googleDrive(let folder) = browser.location {
                    return account.browserID == folder.browserID
                }
                if case .directory(let drive) = root {
                    return browser.cloudAvailabilityFolder?.observation?.rootURL == drive
                }
                return root.sharesCloudConnection(with: browser.location)
            default: return false
            }
        }?.route
    }

    init(choices: [Choice], selected: Route?) {
        self.choices = choices
        initialRow = choices.firstIndex { $0.route == selected } ?? 0
        let rows = choices.map {
            NativeChoiceSheet<Route>.Row(title: $0.title, detail: $0.detail, value: $0.route,
                confirmationTitle: $0.route.confirmationTitle, icon: $0.icon(maximumSize: 18))
        }
        let usesFilter = Self.offersFilter(for: choices.count)
        sheet = NativeChoiceSheet(title: "Cloud Storage", heading: "Connections and providers", rows: rows,
            primary: .init(title: "Open", identifier: "cloud-connection-confirm") { route, _ in route },
            initialSelection: initialRow,
            filterPrompt: usesFilter ? "Filter providers or open connections" : nil,
            size: .init(width: 500, height: CGFloat((usesFilter ? 132 : 96) + 38 * min(8, choices.count))), fitsShortList: !usesFilter)
    }

    func choose(in window: NSWindow, whileCurrent: @escaping @MainActor () -> Bool) async -> Route? {
        guard let route = await sheet.choose(in: window), !Task.isCancelled, whileCurrent(),
              choices.contains(where: { $0.route == route }) else { return nil }
        if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        return window.isKeyWindow && whileCurrent() ? route : nil
    }

    #if DEBUG
    func verifyCapture(to url: URL) async throws -> Bool {
        guard let content = sheet.contentForVerification else { return false }
        let brandRoutes: [Route] = [.syncedDrive(.googleDrive), .syncedDrive(.googleDriveMirror), .syncedDrive(.dropboxDrive)]
        guard brandRoutes.allSatisfy({ route in
            choices.contains { $0.route == route && $0.icon(maximumSize: 18)?.isTemplate == false }
        }) else { return false }
        var table: NSTableView?, confirm: NSButton?
        var hasCancel = false, hasFilter = false
        func findControls(in view: NSView) {
            if let choices = view as? NSTableView { table = choices }
            if let button = view as? NSButton {
                if button.accessibilityIdentifier() == "cloud-connection-confirm" { confirm = button }
                if button.keyEquivalent == "\u{1b}" { hasCancel = true }
            }
            if view is NSSearchField { hasFilter = true }
            for child in view.subviews {
                findControls(in: child)
            }
        }
        findControls(in: content)
        guard let table, let confirm, table.numberOfRows == choices.count, confirm.keyEquivalent == "\r",
              hasCancel, hasFilter == Self.offersFilter(for: choices.count), table.selectedRow == initialRow else { return false }
        let priorRow = table.selectedRow
        for (index, choice) in choices.enumerated() {
            table.selectRowIndexes(.init(integer: index), byExtendingSelection: false)
            guard confirm.isEnabled, confirm.title == choice.route.confirmationTitle else { return false }
        }
        table.selectRowIndexes(.init(integer: priorRow), byExtendingSelection: false)
        try await sheet.captureForVerification(to: url)
        return true
    }
    #endif
}

@MainActor extension BrowserViewController {
    var showsCloudConnectionChooser: Bool { CloudConnectionChooser.available(in: self).count > 1 }
    var canOpenCloudConnectionChooser: Bool { canOpenCloudFolder && showsCloudConnectionChooser }

    @objc func openCloudConnectionChooser(_ sender: Any?) {
        guard canOpenCloudConnectionChooser, let window = viewIfLoaded?.window, window.isKeyWindow else { return }
        let tab = activeID, visit = locationVisitID
        Task { [weak self, weak window] in
            guard let self, let window, viewIfLoaded?.window === window, window.isKeyWindow,
                  activeID == tab, locationVisitID == visit, canOpenCloudConnectionChooser else { return }
            let choices = CloudConnectionChooser.available(in: self)
            let current = CloudConnectionChooser.initialRoute(in: self, among: choices)
            @MainActor func sameVisit() -> Bool {
                !Task.isCancelled && activeID == tab && locationVisitID == visit && canOpenCloudConnectionChooser
                    && viewIfLoaded?.window === window
            }
            let selection = await CloudConnectionChooser(choices: choices, selected: current).choose(in: window, whileCurrent: sameVisit)
            guard let selection, activeID == tab, locationVisitID == visit, canOpenCloudConnectionChooser,
                  viewIfLoaded?.window === window, window.isKeyWindow,
                  CloudConnectionChooser.available(in: self).contains(where: { $0.route == selection }) else { return }
            selection.open(from: self)
        }
    }

    #if DEBUG
    func verifyCloudConnectionChooser(to url: URL) async throws -> Bool {
        guard isControlledVerification else { return false }
        let choices = CloudConnectionChooser.available(in: self)
        let routes = choices.map(\.route)
        guard MacSyncedCloudDrive.allCases.allSatisfy({ routes.contains(.syncedDrive($0)) }),
              routes.contains(.syncedFolder), routes.contains(.webDAV(.nextcloud)),
              routes.contains(.webDAV(.ownCloudServer)), routes.contains(.webDAV(.koofr)),
              routes.contains(.webDAV(.hetznerStorageBox)), routes.contains(.webDAV(.pCloud)),
              routes.contains(.webDAV(.kDrive)) == ApplicationWebDAV.available,
              routes.contains(.webDAV(.fastmail)) == ApplicationWebDAV.available,
              routes.contains(.webDAV(.pydioCells)) == ApplicationWebDAV.available,
              routes.contains(.dropbox(.appFolder)) == ApplicationDropbox.availableModes.contains(.appFolder),
              routes.contains(.dropbox(.personalDropbox)) == ApplicationDropbox.availableModes.contains(.personalDropbox),
              routes.contains(.webDAV(.ownCloudInfiniteScale)) == ApplicationWebDAV.available,
              routes.contains(.webDAV(.openCloud)) == ApplicationWebDAV.available,
              routes.contains(.oneDrive) == ApplicationOneDrive.available,
              routes.contains(.seafile) == ApplicationSeafile.available,
              routes.contains(.s3Bucket) == ApplicationS3Bucket.available else {
            return false
        }
        let selected = CloudConnectionChooser.initialRoute(in: self, among: choices)
        return try await CloudConnectionChooser(choices: choices, selected: selected).verifyCapture(to: url)
    }

    func verifyOpenCloudChoice(_ root: BrowserLocation) -> Bool {
        guard isControlledVerification, let choice = CloudConnectionChooser.available(in: self).first,
              choice.route == .connected(root) else { return false }
        return choice.route.open(from: self)
    }

    func hasOpenCloudChoiceForVerification(_ root: BrowserLocation) -> Bool {
        isControlledVerification && CloudConnectionChooser.available(in: self).contains { $0.route == .connected(root) }
    }

    func hasDefaultReconnectCloudChoiceForVerification(_ location: BrowserLocation) -> Bool {
        guard isControlledVerification else { return false }
        let choices = CloudConnectionChooser.available(in: self)
        return CloudConnectionChooser.initialRoute(in: self, among: choices) == .reconnect(location)
    }
    #endif
}
