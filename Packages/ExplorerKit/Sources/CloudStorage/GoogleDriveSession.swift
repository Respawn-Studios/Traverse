import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ArchiveProduction) import FileOperations
import Foundation

/// Metadata for the selected Shared Drive. A checked file can request a

/// One app-owned Drive account. Picker and account consent stay separate;
/// only an exact whole-Drive grant admits the My Drive root.
@_spi(ApplicationOwnership)
public actor GoogleDriveSession {
    public static let maximumTextBytes = 64 << 10
    public static let maximumDownloadBytes = 256 << 20
    static let maximumBufferedDownloadBytes = CloudDownloadProducer.maximumBufferedBytes
    public static let maximumDownloadGroupCount = 8
    static let maximumSelectedItems = 32
    static let folderPageSize = 24
    static let maximumFolderDepth = 8
    static let downloadTreeFields = "id,name,mimeType,version,trashed,parents,driveId,size,sha256Checksum,capabilities(canListChildren,canDownload,canCopy)"
    static let maximumWorkspaceExportBytes = 10_000_000
    let transport: GoogleDriveHTTPTransport
    var connection: Connection?
    var generation = UUID()
    var pending: UUID?
    var folder: FolderListing?
    var offeredDocumentEdit: UUID?
    var offeredTrashChange: UUID?
    var offeredMove: UUID?
    var renewal: AccountRenewal?
    var activeStarChanges: [String: UUID] = [:]
    var offeredFolderColor: UUID?

    struct AccountRenewal {
        let id: UUID
        let task: Task<Void, Error>
    }
    struct AccountSignIn: Sendable {
        let clientSecret: GoogleDriveDesktopPicker.ClientSecret?
        var vault: GoogleDriveAccountVault?
        var shortcutID: UUID?
    }
    struct Connection: Sendable {
        let account: String
        var grant: Grant
        let clientID: String
        var items: [GoogleDriveSelectedItem]
        var signIn: AccountSignIn? = nil
        var accountDisplayName: String? = nil
        var accountStorage: GoogleDriveStorageSummary? = nil
        var accountNickname: String? = nil

        var binding: Data { Self.binding(clientID: clientID, account: account, access: grant.access) }

        static func binding(clientID: String, account: String, access: Access) -> Data {
            let scope = access == .account ? "\0" + access.scope : ""
            return Data(SHA256.hash(data: Data((clientID + "\0" + account + scope).utf8)))
        }
    }
    enum Access: Equatable, Sendable {
        case picker, account
        var scope: String { self == .picker ? GoogleDriveDesktopPicker.scope : GoogleDriveAccountConsent.scope }
    }
    struct Grant: Sendable {
        let value: String
        let expires: ContinuousClock.Instant
        let access: Access
        var refreshToken: String? = nil
        var refreshExpires: Date? = nil
        var isCurrent: Bool { expires > .now }
    }
    struct FolderComponent: Equatable, Sendable {
        let id: String
        let name: String
        var browserLocation: GoogleDriveFolderLocation? = nil
    }
    struct FolderPath: Sendable {
        let id: String
        let ancestors: [FolderComponent]
    }
    struct BrowserFolders: Sendable {
        let accountBinding: Data
        let selectedParent: String?
        var paths: [UUID: FolderPath]
        var displayed: FolderListing?
        var pending: UUID?
    }
    struct FolderListing: Sendable {
        let page: GoogleDriveFolderPage
        let ancestors: [FolderComponent]
        let current: FolderComponent
        let cursor: FolderCursor
        let nextPageToken: String?
        let destination: GoogleDriveCopyDestination?
    }
    struct AccountCollectionBrowser: Sendable {
        let location: GoogleDriveFolderLocation
        let accountBinding: Data
        let collection: GoogleDriveAccountCollection
        var displayed: AccountCollectionPage? = nil
    }
    struct AccountCollectionPage: Sendable {
        let page: GoogleDriveFolderPage
        let records: [String: Metadata]
        let cursor: FolderCursor
        let nextPageToken: String?
    }
    struct SharedDriveRoute: Sendable {
        let location: GoogleDriveFolderLocation
        /// Empty at the account catalog. Otherwise the first ID names the drive and its root folder.
        let trail: [FolderComponent]
    }
    struct SharedDriveBrowser: Sendable {
        let catalog: GoogleDriveFolderLocation
        let accountBinding: Data
        var routes: [UUID: SharedDriveRoute]
        var displayed: SharedDrivePage?
        var pending: UUID?
    }
    struct SharedDrivePage: Sendable {
        let page: GoogleDriveFolderPage
        let route: SharedDriveRoute
        let records: [String: Metadata]
        let cursor: FolderCursor
        let nextPageToken: String?
    }
    struct SharedDriveObservation {
        let folderVersions: [String]
        let canAddChildren: Bool
        let canDownload: Bool
    }
    struct SharedDriveRead {
        let shown: SharedDrivePage
        let drive: FolderComponent
        let folder: FolderComponent
        let connection: Connection
        let generation: UUID
        let attempt: UUID
        var browserID: UUID { shown.route.location.browserID }

        func selecting(_ id: String) throws -> SharedDriveItemRead {
            guard let row = shown.records[id], row.sharedDriveVersion != nil else { throw GoogleDriveFailure.unsupportedItem }
            return .init(scope: self, selected: row)
        }
    }
    struct SharedDriveItemRead {
        let scope: SharedDriveRead
        let selected: Metadata
    }
    struct SharedDrivePublicationFolder {
        let read: SharedDriveRead
        var created: GoogleDriveCopyIntent? = nil

        var id: String { created?.fileID ?? read.folder.id }
        var trail: [FolderComponent] {
            guard let created else { return read.shown.route.trail }
            return read.shown.route.trail + [.init(id: created.fileID, name: created.name)]
        }
    }
    struct SharedDrivePublicationVerification {
        let parentVersions: [String]
        let itemVersion: String
    }
    enum DriveNameSearch {
        case personal(FolderListing, Connection, generation: UUID)
        case shared(SharedDriveRead, Connection)

        var folder: FolderComponent {
            switch self { case .personal(let origin, _, _): origin.current; case .shared(let read, _): read.folder }
        }
        var depth: Int {
            switch self { case .personal(let origin, _, _): origin.ancestors.count + 1; case .shared(let read, _): read.shown.route.trail.count }
        }
        var generation: UUID {
            switch self { case .personal(_, _, let current): current; case .shared(let read, _): read.generation }
        }
        var grant: Grant {
            switch self { case .personal(_, let live, _), .shared(_, let live): live.grant }
        }
        var sharedDriveID: String? {
            if case .shared(let read, _) = self { return read.drive.id }
            return nil
        }
    }
    struct DriveSearchFolder: Equatable {
        let id: String
        let name: String
        let versions: [String]
    }
    struct DriveVersionRead {
        enum Source {
            case personal(FileReadSelection)
            case shared(SharedDriveItemRead, folderVersions: [String])
        }
        let source: Source
        let connection: Connection
        let generation: UUID
    }
    struct DriveMembership: Decodable {
        let id: String
        let name: String
        let hidden: Bool?
        let capabilities: Metadata.Capabilities?
        var isVisible: Bool {
            GoogleDriveDesktopPicker.validFileID(id) && !name.isEmpty && name.utf8.count <= 1_024 && hidden != true
        }
    }
    struct ChildPage: Decodable {
        let nextPageToken: String?
        let incompleteSearch: Bool?
        let files: [Metadata]?
    }
    /// The provider may expose any number of pages. Keep only the recent
    /// cursor trail per active folder; the first page never needs a token.
    struct FolderCursor: Sendable {
        let number: Int
        let namePrefix: String?
        let starredOnly: Bool
        private let trail: [String]

        init(namePrefix: String? = nil, starredOnly: Bool = false, number: Int = 1, trail: [String] = []) {
            self.namePrefix = namePrefix
            self.starredOnly = starredOnly
            self.number = number
            self.trail = trail
        }

        var token: String? { trail.last }
        var canGoBack: Bool { number == 2 || trail.count > 1 }

        func next(_ token: String) throws -> Self {
            guard number < .max else { throw GoogleDriveFailure.responseLimit }
            return .init(namePrefix: namePrefix, starredOnly: starredOnly, number: number + 1, trail: Array((trail + [token]).suffix(32)))
        }
        func previous() throws -> Self {
            guard canGoBack else { throw GoogleDriveFailure.unsupportedItem }
            return .init(namePrefix: namePrefix, starredOnly: starredOnly, number: number - 1, trail: Array(trail.dropLast()))
        }
        func accepts(_ token: String) -> Bool {
            (1...4_096).contains(token.utf8.count) && token.utf8.allSatisfy({ (33...126).contains($0) }) && !trail.contains(token)
        }
    }
    var browsers: [UUID: BrowserFolders] = [:]
    var accountCollections: [UUID: AccountCollectionBrowser] = [:]
    var sharedDriveBrowsers: [UUID: SharedDriveBrowser] = [:]
    var hasRoomForBrowser: Bool { browsers.count + accountCollections.count + sharedDriveBrowsers.count < 8 }

    public init() { transport = .init() }
    init(transport: GoogleDriveHTTPTransport) { self.transport = transport }
    #if DEBUG
    @_spi(Qualification)
    public init(generatedTransport: @escaping @Sendable (URLRequest, Int) async throws -> Data) {
        transport = .init(send: generatedTransport)
    }
    #endif

    public func addSelectedFile(_ picker: GoogleDriveDesktopPicker, callback: GoogleDriveDesktopPicker.Callback,
                                clientSecret: GoogleDriveDesktopPicker.ClientSecret? = nil)
        async throws -> [GoogleDriveSelectedItem] {
        guard picker.selection == .file, pending == nil else { throw GoogleDriveFailure.serviceUnavailable }
        let current = generation
        let attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        var admitted = try await authorize(picker, callback: callback, clientSecret: clientSecret, generation: current)
        let description = try await metadata(callback.fileID, grant: admitted.grant)
        try check(generation: current)
        guard !description.isFolder else { throw GoogleDriveFailure.unsupportedItem }
        var items = admitted.items
        if let index = items.firstIndex(where: { $0.id == description.id }) {
            items[index] = description.item
        } else {
            guard items.count < Self.maximumSelectedItems else { throw GoogleDriveFailure.responseLimit }
            items.append(description.item)
        }
        admitted.items = items
        connection = admitted
        folder = nil
        return items
    }

    public func selectFolder(_ picker: GoogleDriveDesktopPicker, callback: GoogleDriveDesktopPicker.Callback,
                             clientSecret: GoogleDriveDesktopPicker.ClientSecret? = nil) async throws -> GoogleDriveFolderPage {
        guard picker.selection == .folder, pending == nil else { throw GoogleDriveFailure.serviceUnavailable }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let admitted = try await authorize(picker, callback: callback, clientSecret: clientSecret, generation: current)
        let observed: FolderListing
        do {
            observed = try await observeFolderPage(callback.fileID, ancestors: [], cursor: .init(),
                connection: admitted, generation: current)
        } catch GoogleDriveFailure.serviceUnavailable {
            throw GoogleDriveFailure.folderListingUnavailable
        } catch is URLError {
            try Task.checkCancellation()
            throw GoogleDriveFailure.folderListingUnavailable
        }
        try check(generation: current)
        connection = admitted
        folder = observed
        return observed.page
    }

    /// The account route starts with Google's documented My Drive alias. It
    /// resolves that alias once, then issues the same checked folder handles.
    public func connectAccount(_ consent: GoogleDriveAccountConsent, callback: GoogleDriveAccountConsent.Callback,
                               clientSecret: GoogleDriveDesktopPicker.ClientSecret?,
                               matching identity: GoogleDriveReconnectIdentity? = nil,
                               nickname: String? = nil) async throws -> GoogleDriveFolderPage {
        guard connection == nil, pending == nil, renewal == nil else { throw GoogleDriveFailure.accountChanged }
        guard consent.installedCallbackScheme == nil || clientSecret == nil else { throw GoogleDriveFailure.invalidConfiguration }
        guard callback.state == consent.attempt.state else { throw GoogleDriveFailure.invalidCallback }
        let current = generation, request = UUID()
        pending = request
        defer { if pending == request { pending = nil } }
        var grant = try await exchange(consent.attempt, code: callback.code, access: .account, clientSecret: clientSecret)
        if consent.mode == .sessionOnly {
            grant.refreshToken = nil
            grant.refreshExpires = nil
        }
        return try await establishAccount(grant, clientID: consent.attempt.clientID, signIn: .init(clientSecret: clientSecret),
                                          expected: nil, matching: identity, nickname: nickname, generation: current)
    }

    /// Called after the user chooses to keep the signed-in account on this Mac.
    @discardableResult
    public func rememberAccount(in vault: GoogleDriveAccountVault, defaultNickname: String? = nil,
                                updating shortcut: GoogleDriveAccountVault.SavedShortcut? = nil)
        async throws -> GoogleDriveAccountVault.SavedShortcut {
        guard let connection, connection.grant.access == .account, let refreshToken = connection.grant.refreshToken,
              pending == nil, renewal == nil, browsers.isEmpty, accountCollections.isEmpty else { throw GoogleDriveFailure.accountCredentialUnavailable }
        let current = generation, request = UUID()
        pending = request
        defer { if pending == request { pending = nil } }
        let record = try GoogleDriveRememberedAccount(account: connection.account, refreshToken: refreshToken,
            expires: connection.grant.refreshExpires, nickname: connection.accountNickname ?? defaultNickname)
        try check(generation: current)
        let remembered = try await vault.remember(record, for: connection.clientID, updating: shortcut)
        try check(generation: current)
        self.connection?.signIn?.vault = vault
        self.connection?.signIn?.shortcutID = remembered.id
        return remembered
    }

    /// Resume the exact stored account after an explicit Connect request. A
    /// missing record can use ordinary consent; denied or changed records fail.
    public func resumeAccount(clientID: String, clientSecret: GoogleDriveDesktopPicker.ClientSecret?,
                              from vault: GoogleDriveAccountVault,
                              matching identity: GoogleDriveReconnectIdentity? = nil,
                              nickname: String? = nil,
                              shortcut: GoogleDriveAccountVault.SavedShortcut? = nil) async throws -> GoogleDriveFolderPage? {
        guard connection == nil, pending == nil, renewal == nil else { throw GoogleDriveFailure.accountChanged }
        let current = generation, request = UUID()
        pending = request
        defer { if pending == request { pending = nil } }
        guard let stored = try await vault.rememberedSignIn(for: clientID, matching: shortcut) else { return nil }
        let saved = stored.account
        try check(generation: current)
        if let identity, identity.binding != Connection.binding(clientID: clientID, account: saved.account, access: .account) {
            throw GoogleDriveFailure.accountChanged
        }
        let grant = try await refreshAccountGrant(saved, clientID: clientID, clientSecret: clientSecret)
        return try await establishAccount(grant, clientID: clientID,
                                          signIn: .init(clientSecret: clientSecret, vault: vault, shortcutID: stored.shortcut.id),
                                          expected: saved, matching: identity, nickname: nickname, generation: current)
    }

    /// Resolve the one explicitly selected saved identity before reauthorizing
    /// it. This does not return its credential or make a provider request.
    public func savedAccountIdentity(_ shortcut: GoogleDriveAccountVault.SavedShortcut, clientID: String,
                                     in vault: GoogleDriveAccountVault) async throws -> GoogleDriveReconnectIdentity {
        guard let stored = try await vault.rememberedAccount(for: clientID, matching: shortcut) else {
            throw GoogleDriveFailure.accountCredentialUnavailable
        }
        return .init(binding: Connection.binding(clientID: clientID, account: stored.account, access: .account))
    }

    /// Reuses an active account only if the selected local shortcut still
    /// identifies that account. The check does not send a provider request.
    public func matchesSavedAccount(_ shortcut: GoogleDriveAccountVault.SavedShortcut, in vault: GoogleDriveAccountVault) async throws -> Bool {
        guard let connection, connection.grant.access == .account else { return false }
        let current = generation
        let saved = try await vault.rememberedAccount(for: connection.clientID, matching: shortcut)
        try check(generation: current)
        return connection.account == saved?.account
    }

    func establishAccount(_ grant: Grant, clientID: String, signIn: AccountSignIn,
                                  expected saved: GoogleDriveRememberedAccount?, matching identity: GoogleDriveReconnectIdentity?,
                                  nickname: String?, generation current: UUID) async throws -> GoogleDriveFolderPage {
        try check(generation: current)
        let profile = try await accountProfile(grant)
        try check(generation: current)
        guard saved == nil || profile.user.permissionId == saved?.account else { throw GoogleDriveFailure.accountChanged }
        let connectionNickname = ConnectionNickname.normalized(nickname) ?? saved?.nickname
        let admitted = Connection(account: profile.user.permissionId, grant: grant, clientID: clientID, items: [],
            signIn: signIn, accountDisplayName: profile.user.displayLabel, accountStorage: profile.storageQuota?.summary,
            accountNickname: connectionNickname)
        if let identity, identity.binding != admitted.binding { throw GoogleDriveFailure.accountChanged }
        let root = try await metadata("root", grant: grant, for: .listFolder, resolvingAccountRoot: true)
        try check(generation: current)
        guard root.isFolder, root.driveId == nil else { throw GoogleDriveFailure.folderListingUnavailable }
        let observed = try await observeFolderPage(root.id, ancestors: [], cursor: .init(), connection: admitted, generation: current)
        try check(generation: current)
        if let saved {
            try await persistRememberedAccount(saved, grant: grant, nickname: connectionNickname, clientID: clientID, signIn: signIn)
            try check(generation: current)
        }
        connection = admitted
        folder = observed
        return observed.page
    }

    func refreshAccountGrant(_ saved: GoogleDriveRememberedAccount, clientID: String,
                                     clientSecret: GoogleDriveDesktopPicker.ClientSecret?) async throws -> Grant {
        guard saved.expires.map({ $0 > Date() }) ?? true else { throw GoogleDriveFailure.accountNeedsSignIn }
        do {
            return try await requestGrant(parameters: [.init(name: "grant_type", value: "refresh_token"),
                .init(name: "refresh_token", value: saved.refreshToken), .init(name: "client_id", value: clientID)],
                access: .account, clientSecret: clientSecret, retainingRefresh: saved)
        } catch GoogleDriveFailure.authorizationCodeRejected { throw GoogleDriveFailure.accountNeedsSignIn }
    }

    func persistRememberedAccount(_ saved: GoogleDriveRememberedAccount, grant: Grant, nickname: String?,
                                          clientID: String, signIn: AccountSignIn) async throws {
        guard let vault = signIn.vault, let id = signIn.shortcutID, let token = grant.refreshToken,
              token != saved.refreshToken || grant.refreshExpires != saved.expires || nickname != saved.nickname else { return }
        let updated = try GoogleDriveRememberedAccount(account: saved.account, refreshToken: token, expires: grant.refreshExpires,
            nickname: nickname)
        try await vault.replace(saved, with: updated, for: clientID, id: id)
    }

    /// Renew only at an admitted request's entry. An in-flight action keeps
    /// its captured grant and handles uncertainty without replaying requests.
    func prepareConnection(_ captured: Connection, generation current: UUID) async throws -> Connection {
        let active = try requireConnection(captured.binding, generation: current)
        guard let signIn = active.signIn, active.grant.expires <= .now + .seconds(20) else { return active }
        guard let token = active.grant.refreshToken else {
            if active.grant.isCurrent { return active }
            throw GoogleDriveFailure.accountNeedsSignIn
        }
        let submitted: AccountRenewal
        if let renewal { submitted = renewal }
        else {
            let saved = try GoogleDriveRememberedAccount(account: active.account, refreshToken: token,
                expires: active.grant.refreshExpires, nickname: active.accountNickname)
            submitted = .init(id: UUID(), task: Task { [self] in
                let grant = try await refreshAccountGrant(saved, clientID: active.clientID, clientSecret: signIn.clientSecret)
                try check(generation: current)
                let returned = try await accountProfile(grant)
                try check(generation: current)
                guard returned.user.permissionId == saved.account else { throw GoogleDriveFailure.accountChanged }
                try await persistRememberedAccount(saved, grant: grant, nickname: saved.nickname, clientID: active.clientID, signIn: signIn)
                var checked = try requireConnection(active.binding, generation: current)
                checked.grant = grant
                checked.accountDisplayName = returned.user.displayLabel
                checked.accountStorage = returned.storageQuota?.summary
                connection = checked
            })
            renewal = submitted
        }
        defer { if renewal?.id == submitted.id { renewal = nil } }
        try await submitted.task.value
        return try requireConnection(captured.binding, generation: current)
    }

    func requireConnection(_ binding: Data, generation current: UUID) throws -> Connection {
        try check(generation: current)
        guard let connection, connection.binding == binding else { throw GoogleDriveFailure.accountChanged }
        return connection
    }

    public func checkAccountStorage(in page: GoogleDriveFolderPage) async throws -> GoogleDriveStorageSummary? {
        guard page.canCheckAccountStorage, let location = page.browserPath.last,
              let captured = connection, captured.grant.access == .account else { throw GoogleDriveFailure.changed }
        let current = generation
        func requireDisplayedPage() throws {
            let active = try requireConnection(captured.binding, generation: current)
            guard let browser = browsers[location.browserID], browser.accountBinding == active.binding, browser.pending == nil,
                  let displayed = browser.displayed, displayed.page.id == page.id, displayed.current.browserLocation == location,
                  displayed.page.canCheckAccountStorage else { throw GoogleDriveFailure.changed }
        }
        try requireDisplayedPage()
        let active = try await prepareConnection(captured, generation: current)
        try requireDisplayedPage()
        let profile = try await accountProfile(active.grant, storageOnly: true)
        try requireDisplayedPage()
        guard profile.user.permissionId == active.account else { throw GoogleDriveFailure.accountChanged }
        return profile.storageQuota?.summary
    }

    public func navigate(from page: GoogleDriveFolderPage, to destination: GoogleDriveFolderPage.Destination) async throws -> GoogleDriveFolderPage {
        if page.isSharedDriveBrowser { return try await navigateSharedDrive(from: page, to: destination) }
        if page.isAccountCollection { return try await navigateAccountCollection(from: page, to: destination) }
        guard let folder = listing(for: page), let captured = connection else { throw GoogleDriveFailure.changed }
        let folderID: String, ancestors: [FolderComponent]
        let cursor: FolderCursor
        switch destination {
        case .parent:
            guard let parent = folder.ancestors.last else { throw GoogleDriveFailure.unsupportedItem }
            folderID = parent.id; ancestors = Array(folder.ancestors.dropLast()); cursor = .init()
        case .child(let id):
            let child = try selectedChildFolder(id, in: folder)
            folderID = child.id; ancestors = folder.ancestors + [folder.current]; cursor = .init()
        case .currentPage:
            folderID = folder.current.id; ancestors = folder.ancestors; cursor = folder.cursor
        case .firstPage:
            folderID = folder.current.id; ancestors = folder.ancestors
            cursor = .init(namePrefix: folder.cursor.namePrefix, starredOnly: folder.cursor.starredOnly)
        case .previousPage:
            folderID = folder.current.id; ancestors = folder.ancestors; cursor = try folder.cursor.previous()
        case .nextPage:
            guard folder.page.hasNextPage, let next = folder.nextPageToken else { throw GoogleDriveFailure.unsupportedItem }
            folderID = folder.current.id; ancestors = folder.ancestors; cursor = try folder.cursor.next(next)
        case .namePrefix(let name):
            guard Self.validNamePrefix(name) else { throw GoogleDriveFailure.unsupportedItem }
            folderID = folder.current.id; ancestors = folder.ancestors
            cursor = .init(namePrefix: name, starredOnly: folder.cursor.starredOnly)
        case .clearNameSearch:
            folderID = folder.current.id; ancestors = folder.ancestors; cursor = .init(starredOnly: folder.cursor.starredOnly)
        case .starredOnly(let starred):
            folderID = folder.current.id; ancestors = folder.ancestors
            cursor = .init(namePrefix: folder.cursor.namePrefix, starredOnly: starred)
        }
        if let origin = folder.current.browserLocation {
            guard let browser = browsers[origin.browserID], browser.accountBinding == captured.binding else {
                throw GoogleDriveFailure.changed
            }
            let path = FolderPath(id: folderID, ancestors: ancestors)
            let target = try browserLocation(of: path, in: origin.browserID, under: browser, namedFrom: folder)
            return try await readBrowserFolder(target, path: path, cursor: cursor, browser: browser,
                                               connection: captured, generation: generation)
        }
        guard pending == nil else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try checkFolderSelection(folder, generation: current)
        let observed = try await observeFolderPage(folderID, ancestors: ancestors, cursor: cursor,
                                                   connection: connection, generation: current)
        try check(generation: current)
        self.folder = observed
        return observed.page
    }

    /// Starts a separate tab at the exact authorized folder shown in the Picker.
    /// Its first metadata load and later visits use the same provider checks.
    public func beginBrowser(from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        guard pending == nil, let folder, folder.page.id == page.id, page.browserPath.isEmpty,
              let connection, connection.grant.isCurrent || connection.signIn != nil else { throw GoogleDriveFailure.changed }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let root = GoogleDriveFolderLocation(browserID: UUID(), id: UUID(), name: folder.current.name)
        browsers[root.browserID] = .init(accountBinding: connection.binding, selectedParent: folder.ancestors.last?.id,
                                        paths: [root.id: .init(id: folder.current.id, ancestors: [])])
        return root
    }

    /// Open the exact selected folder with independent paging and navigation.
    /// Recreate its checked ancestor locations for the new browser ID so Up
    /// still leads to the original folder and cannot cross the granted root.
    public func openChildInSeparateBrowser(id: String, from page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderPage {
        if page.isSharedDriveBrowser { return try await openSharedDriveChildInSeparateBrowser(id: id, from: page) }
        guard pending == nil, let connection, let shown = listing(for: page),
              let origin = shown.current.browserLocation, let browser = browsers[origin.browserID],
              browser.accountBinding == connection.binding, browser.pending == nil else { throw GoogleDriveFailure.changed }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let child = try selectedChildFolder(id, in: shown)
        let current = generation
        return try await openFolderInSeparateBrowser(.init(id: child.id, name: child.name), after: shown.ancestors + [shown.current],
            from: shown, selectedParent: browser.selectedParent, connection: connection, generation: current)
    }

    public func openCurrentFolderInNewTab(from page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderPage {
        guard pending == nil, page.canOpenCurrentFolderInNewTab,
              let captured = connection, captured.grant.access == .account,
              let shown = listing(for: page), let location = shown.current.browserLocation,
              let browser = browsers[location.browserID], browser.accountBinding == captured.binding,
              browser.selectedParent == nil, browser.pending == nil else { throw GoogleDriveFailure.changed }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let current = generation
        let connection = try await prepareConnection(captured, generation: current)
        try checkFolderSelection(shown, generation: current)
        return try await openFolderInSeparateBrowser(shown.current, after: shown.ancestors, from: shown,
            selectedParent: nil, connection: connection, generation: current, recheckingSelection: {
                _ = try await self.validateBrowserRoute(shown, connection: connection, generation: current)
            })
    }

    /// Follow a listed folder shortcut through the authenticated My Drive root.
    /// The target needs an ordinary account route under that root.
    public func openFolderShortcut(id: String, from page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderPage {
        guard pending == nil, page.showsAccountDrive, let captured = connection, captured.grant.access == .account else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let selected = try itemForRead(id: id, in: page, connection: captured)
        guard let expected = selected.item.shortcutTarget, expected.isFolder, let shown = selected.folder,
              let origin = shown.current.browserLocation, let browser = browsers[origin.browserID],
              browser.selectedParent == nil else { throw GoogleDriveFailure.unsupportedItem }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        let root = shown.ancestors.first ?? shown.current

        try await requireShortcut(expected, selected: selected, connection: connection, generation: current)
        let route = try await myDriveFolderTrail(from: expected.targetID, to: root.id, selection: selected,
            connection: connection, generation: current, invalidRoute: .shortcutTargetUnavailable)
        guard let target = route.last, route.first?.name.utf8.elementsEqual(root.name.utf8) == true else {
            throw GoogleDriveFailure.shortcutTargetUnavailable
        }
        return try await openFolderInSeparateBrowser(target, after: Array(route.dropLast()), from: shown,
            selectedParent: nil, connection: connection, generation: current) {
                try await self.requireShortcut(expected, selected: selected, connection: connection, generation: current)
            }
    }

    /// Reveal a checked file shortcut in its ordinary My Drive folder.
    public func showFileShortcutTarget(id: String, from page: GoogleDriveFolderPage)
        async throws -> (page: GoogleDriveFolderPage, itemID: String) {
        guard pending == nil, page.showsAccountDrive, let captured = connection, captured.grant.access == .account else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let selected = try itemForRead(id: id, in: page, connection: captured)
        guard let shortcut = selected.item.shortcutTarget, !shortcut.isFolder, let shown = selected.folder,
              let origin = shown.current.browserLocation, let browser = browsers[origin.browserID],
              browser.selectedParent == nil else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        try await requireShortcut(shortcut, selected: selected, connection: live, generation: current)
        func observeTarget() async throws -> Metadata {
            let file = try await metadata(shortcut.targetID, grant: live.grant, for: .shortcutFile)
            try checkReadSelection(selected, generation: current)
            guard file.ownedByMe == true, file.driveId == nil, file.mimeType == shortcut.mimeType,
                  !file.isFolder, file.sharedDriveVersion != nil,
                  Self.validNamePrefix(file.name) else { throw GoogleDriveFailure.shortcutTargetUnavailable }
            return file
        }
        let target = try await observeTarget()
        guard let parents = target.parents, parents.count == 1, let parent = parents.first, parent != target.id,
              GoogleDriveDesktopPicker.validFileID(parent) else { throw GoogleDriveFailure.shortcutTargetUnavailable }
        let originRoot = shown.ancestors.first ?? shown.current
        let route = try await myDriveFolderTrail(from: parent, to: originRoot.id, selection: selected,
            connection: live, generation: current, invalidRoute: .shortcutTargetUnavailable)
        guard let destination = route.last, route.first?.name.utf8.elementsEqual(originRoot.name.utf8) == true else {
            throw GoogleDriveFailure.shortcutTargetUnavailable
        }
        func requireTarget() async throws {
            let fresh = try await observeTarget()
            guard fresh.name.utf8.elementsEqual(target.name.utf8), fresh.parents == parents,
                  fresh.sharedDriveVersion == target.sharedDriveVersion else { throw GoogleDriveFailure.changed }
        }
        let opened = try await openFolderInSeparateBrowser(destination, after: Array(route.dropLast()), from: shown,
            selectedParent: nil, connection: live, generation: current, cursor: .init(namePrefix: target.name)) {
                try await self.requireShortcut(shortcut, selected: selected, connection: live, generation: current)
                try await requireTarget()
            }
        do {
            try await requireTarget()
            guard opened.items.contains(where: { $0.id == target.id && !$0.isFolder && $0.name.utf8.elementsEqual(target.name.utf8) })
            else { throw GoogleDriveFailure.shortcutTargetUnavailable }
            return (opened, target.id)
        } catch {
            if let location = opened.browserPath.last { closeBrowser(location.browserID) }
            throw error
        }
    }

    func requireShortcut(_ expected: DriveShortcutTarget, selected: FileReadSelection,
        connection: Connection, generation: UUID) async throws {
        _ = try await validateBrowserRoute(selected.folder, connection: connection, generation: generation)
        let fresh = try await observeReadItem(selected, grant: connection.grant, for: .shortcutTarget, generation: generation)
        guard fresh.name.utf8.elementsEqual(selected.item.name.utf8), fresh.shortcutTarget == expected else {
            throw GoogleDriveFailure.changed
        }
    }

    /// Open the original parent as a separate folder without making the
    /// collection itself into a file-operation source.
    public func openCollectionItemInMyDrive(id: String, from page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderPage {
        guard pending == nil, let captured = connection, captured.grant.access == .account else {
            throw GoogleDriveFailure.changed
        }
        let selected = try itemForRead(id: id, in: page, connection: captured, allowingCollection: true)
        guard page.allowsShowingInMyDrive(selected.item) else { throw GoogleDriveFailure.unsupportedItem }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        let item = try await observeReadItem(selected, grant: connection.grant, for: .myDriveLocation, generation: current)
        guard item.ownedByMe == true, item.driveId == nil, let parents = item.parents, parents.count == 1,
              let parent = parents.first, GoogleDriveDesktopPicker.validFileID(parent) else {
            throw GoogleDriveFailure.collectionLocationUnavailable
        }
        let root = try await metadata("root", grant: connection.grant, for: .listFolder, resolvingAccountRoot: true)
        try checkReadSelection(selected, generation: current)
        guard root.isFolder, root.driveId == nil else { throw GoogleDriveFailure.collectionLocationUnavailable }
        let route = try await myDriveFolderTrail(from: parent, to: root.id, selection: selected,
            connection: connection, generation: current, invalidRoute: .collectionLocationUnavailable)
        guard let folder = route.last, route.first?.name.utf8.elementsEqual(root.name.utf8) == true else {
            throw GoogleDriveFailure.changed
        }
        let opened = try await openFolderInSeparateBrowser(folder, after: Array(route.dropLast()), from: nil,
            selectedParent: nil, connection: connection, generation: current, cursor: .init(namePrefix: item.name),
            recheckingSelection: {
                let fresh = try await self.observeReadItem(selected, grant: connection.grant, for: .myDriveLocation, generation: current)
                guard fresh.ownedByMe == true, fresh.driveId == nil, fresh.parents == parents else { throw GoogleDriveFailure.changed }
            })
        do {
            try checkReadSelection(selected, generation: current)
            guard opened.items.contains(where: {
                $0.id == id && $0.name.utf8.elementsEqual(item.name.utf8) && $0.isFolder == item.isFolder
            }) else { throw GoogleDriveFailure.collectionLocationUnavailable }
            return opened
        } catch {
            if let location = opened.browserPath.last { closeBrowser(location.browserID) }
            throw error
        }
    }

    func myDriveFolderTrail(from target: String, to root: String, selection: FileReadSelection,
        connection: Connection, generation current: UUID, invalidRoute: GoogleDriveFailure) async throws -> [FolderComponent] {
        var trail: [FolderComponent] = [], visited = Set<String>()
        var id = target
        while trail.count < Self.maximumFolderDepth {
            guard visited.insert(id).inserted else { throw invalidRoute }
            let folder = try await metadata(id, grant: connection.grant, for: .shortcutFolder)
            try checkReadSelection(selection, generation: current)
            guard folder.isFolder, folder.driveId == nil else { throw invalidRoute }
            trail.append(.init(id: folder.id, name: folder.name))
            if id == root { return Array(trail.reversed()) }
            guard let parents = folder.parents, parents.count == 1, let parent = parents.first,
                  GoogleDriveDesktopPicker.validFileID(parent) else { throw invalidRoute }
            id = parent
        }
        throw GoogleDriveFailure.responseLimit
    }

    func openFolderInSeparateBrowser(_ child: FolderComponent, after originalTrail: [FolderComponent],
        from source: FolderListing?, selectedParent: String?, connection: Connection, generation current: UUID,
        cursor: FolderCursor = .init(), recheckingSelection: (() async throws -> Void)? = nil) async throws -> GoogleDriveFolderPage {
        try check(generation: current)
        guard source != nil || recheckingSelection != nil else { throw GoogleDriveFailure.changed }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let browserID = UUID()
        var trail: [FolderComponent] = []
        var paths: [UUID: FolderPath] = [:]
        for component in originalTrail {
            let location = GoogleDriveFolderLocation(browserID: browserID, id: UUID(), name: component.name)
            paths[location.id] = .init(id: component.id, ancestors: trail)
            trail.append(.init(id: component.id, name: component.name, browserLocation: location))
        }
        let location = GoogleDriveFolderLocation(browserID: browserID, id: UUID(), name: child.name)
        let path = FolderPath(id: child.id, ancestors: trail)
        paths[location.id] = path
        let opened = BrowserFolders(accountBinding: connection.binding, selectedParent: selectedParent, paths: paths)
        browsers[browserID] = opened
        do {
            let observed = try await readBrowserFolder(location, path: path, cursor: cursor, browser: opened,
                connection: connection, generation: current, recheckingSelection: recheckingSelection)
            try checkFolderSelection(source, generation: current)
            let originalNames = originalTrail.map(\.name) + [child.name]
            guard observed.path.map({ Data($0.utf8) }) == originalNames.map({ Data($0.utf8) }) else { throw GoogleDriveFailure.changed }
            return observed
        } catch {
            closeBrowser(browserID)
            throw error
        }
    }

    func selectedChildFolder(_ id: String, in folder: FolderListing) throws -> GoogleDriveSelectedItem {
        guard folder.page.canOpenChild, id != folder.current.id, !folder.ancestors.contains(where: { $0.id == id }),
              let child = folder.page.items.first(where: { $0.id == id && $0.isFolder }) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        return child
    }

    public func browse(_ location: GoogleDriveFolderLocation) async throws -> GoogleDriveFolderPage {
        if let collection = accountCollections[location.browserID], collection.location == location {
            return try await readAccountCollection(collection, cursor: .init())
        }
        if let sharedDrive = sharedDriveBrowsers[location.browserID], let route = sharedDrive.routes[location.id] {
            return try await readSharedDrive(route, cursor: .init())
        }
        guard let browser = browsers[location.browserID], let path = browser.paths[location.id], let connection,
              connection.binding == browser.accountBinding else { throw GoogleDriveFailure.changed }
        return try await readBrowserFolder(location, path: path, cursor: .init(), browser: browser,
                                           connection: connection, generation: generation)
    }

    public func closeBrowser(_ browserID: UUID) {
        browsers.removeValue(forKey: browserID)
        accountCollections.removeValue(forKey: browserID)
        sharedDriveBrowsers.removeValue(forKey: browserID)
    }

    /// Shared with Me is an account collection and has no writable folder
    /// identity. A Picker grant cannot start this view.
    public func beginSharedBrowser(from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        try beginAccountCollection(.sharedWithMe, from: page)
    }

    public func beginStarredBrowser(from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        try beginAccountCollection(.starred, from: page)
    }

    public func beginRecentBrowser(from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        try beginAccountCollection(.recent, from: page)
    }

    public func beginTrashBrowser(from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        try beginAccountCollection(.trash, from: page)
    }

    public func inspectSharedDriveTrash(in page: GoogleDriveFolderPage) async throws -> GoogleDriveSharedTrashReport {
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read) }
        guard read.shown.page.namePrefix == nil, !read.shown.page.starredOnly else { throw GoogleDriveFailure.unsupportedItem }
        let live = try await prepareConnection(read.connection, generation: read.generation)
        let trail = read.shown.route.trail
        let isRoot = read.folder.id == read.drive.id
        let filter = isRoot ? "trashed = true" : "'\(read.folder.id)' in parents and trashed = true"
        func requireAttempt() throws { try requireSharedDriveRead(read) }
        try requireAttempt()
        let parent = try await inspectSharedDrive(trail, grant: live.grant, requireAttempt: requireAttempt)

        let fields = "id,name,mimeType,size,driveId,trashed,explicitlyTrashed,trashedTime,parents,version,headRevisionId,capabilities(canUntrash)"
        var cursor = FolderCursor(), complete = true
        var items: [GoogleDriveSharedTrashReport.Item] = []
        var observed = Set<String>()
        for _ in 0..<3 {
            try requireAttempt()
            let listing = try await listFiles(matching: filter, fields: fields, token: cursor.token,
                grant: live.grant, sharedDriveID: read.drive.id)
            try requireAttempt()
            guard let listed = listing.files else { throw GoogleDriveFailure.changed }
            if listing.incompleteSearch == true { complete = false }
            for item in listed {
                guard item.trashed, item.driveId == read.drive.id, item.id != read.drive.id, item.id != read.folder.id,
                      isRoot || item.isChild(of: read.folder.id, inSharedDrive: read.drive.id),
                      GoogleDriveDesktopPicker.validFileID(item.id), !item.name.isEmpty, item.name.utf8.count <= 1_024 else {
                    complete = false
                    continue
                }
                guard observed.insert(item.id).inserted else { throw GoogleDriveFailure.changed }
                let restore = parent.canAddChildren ? item.sharedTrashRevision(in: read.drive.id, parent: read.folder.id).map {
                    GoogleDriveSharedTrashReport.RestoreWitness(file: $0, drive: read.drive.id, parent: read.folder.id,
                        page: page.id, session: read.generation)
                } : nil
                items.append(.init(name: item.name, isFolder: item.isFolder, byteCount: item.byteCount.map(Int64.init),
                    trashedAt: GoogleDriveTimestamp.parse(item.trashedTime), explicitlyTrashed: item.explicitlyTrashed, restore: restore))
            }
            guard let next = listing.nextPageToken else { break }
            guard cursor.accepts(next) else { throw GoogleDriveFailure.changed }
            if cursor.number == 3 { complete = false }
            cursor = try cursor.next(next)
        }
        let confirmed = try await inspectSharedDrive(trail, grant: live.grant, requireAttempt: requireAttempt)
        guard confirmed.folderVersions == parent.folderVersions, confirmed.canAddChildren == parent.canAddChildren
        else { throw GoogleDriveFailure.changed }
        try requireAttempt()
        return .init(driveName: read.drive.name, folderName: isRoot ? nil : read.folder.name, items: items, isIncomplete: !complete)
    }

    func beginAccountCollection(_ collection: GoogleDriveAccountCollection, from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        guard pending == nil, let connection, connection.grant.access == .account,
              let shown = listing(for: page), let origin = shown.current.browserLocation,
              let browser = browsers[origin.browserID], browser.accountBinding == connection.binding,
              browser.pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let root = GoogleDriveFolderLocation(browserID: UUID(), id: UUID(), name: collection.title)
        accountCollections[root.browserID] = .init(location: root, accountBinding: connection.binding, collection: collection)
        return root
    }

    /// Register the account's Shared Drives catalog. Its pages never become ordinary file admissions.
    public func beginSharedDrivesBrowser(from page: GoogleDriveFolderPage) throws -> GoogleDriveFolderLocation {
        guard pending == nil, let connection, connection.grant.access == .account,
              let listing = listing(for: page), let source = listing.current.browserLocation,
              let native = browsers[source.browserID], native.accountBinding == connection.binding,
              native.pending == nil else { throw GoogleDriveFailure.changed }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let catalog = GoogleDriveFolderLocation(browserID: UUID(), id: UUID(), name: "Shared Drives")
        sharedDriveBrowsers[catalog.browserID] = .init(catalog: catalog, accountBinding: connection.binding,
            routes: [catalog.id: .init(location: catalog, trail: [])])
        return catalog
    }

    func openSharedDriveChildInSeparateBrowser(id: String, from page: GoogleDriveFolderPage) async throws
        -> GoogleDriveFolderPage {
        guard pending == nil, let captured = connection, captured.grant.access == .account,
              let origin = page.browserPath.last, let browser = sharedDriveBrowsers[origin.browserID],
              browser.accountBinding == captured.binding, browser.pending == nil,
              let shown = browser.displayed, shown.page.id == page.id, shown.route.location == origin else {
            throw GoogleDriveFailure.changed
        }
        guard hasRoomForBrowser else { throw GoogleDriveFailure.responseLimit }
        let child = try selectedSharedDriveFolder(id, in: shown)
        if shown.page.starredOnly {
            _ = try await inspectSharedDriveItem(id: id, in: page, additionalFields: "capabilities(canListChildren)")
            guard hasRoomForBrowser, sharedDriveBrowsers[origin.browserID]?.displayed?.page.id == page.id else {
                throw GoogleDriveFailure.changed
            }
        }
        let current = generation
        let catalog = GoogleDriveFolderLocation(browserID: UUID(), id: UUID(), name: browser.catalog.name)
        var route = SharedDriveRoute(location: catalog, trail: [])
        var routes = [catalog.id: route]
        for var component in shown.route.trail + [.init(id: child.id, name: child.name)] {
            let location = GoogleDriveFolderLocation(browserID: catalog.browserID, id: UUID(), name: component.name)
            component.browserLocation = location
            route = .init(location: location, trail: route.trail + [component])
            routes[location.id] = route
        }
        sharedDriveBrowsers[catalog.browserID] = .init(catalog: catalog, accountBinding: captured.binding, routes: routes)
        do {
            let opened = try await readSharedDrive(route, cursor: .init())
            _ = try requireConnection(captured.binding, generation: current)
            guard let original = sharedDriveBrowsers[origin.browserID], original.displayed?.page.id == page.id,
                  original.pending == nil else { throw GoogleDriveFailure.changed }
            return opened
        } catch {
            closeBrowser(catalog.browserID)
            throw error
        }
    }

    func selectedSharedDriveFolder(_ id: String, in shown: SharedDrivePage) throws -> GoogleDriveSelectedItem {
        guard let item = shown.page.items.first(where: { $0.id == id }), shown.page.allowsOpeningFolder(item),
              !shown.route.trail.contains(where: { $0.id == id }) else { throw GoogleDriveFailure.unsupportedItem }
        return item
    }

    func navigateSharedDrive(from page: GoogleDriveFolderPage, to destination: GoogleDriveFolderPage.Destination)
        async throws -> GoogleDriveFolderPage {
        guard let location = page.browserPath.last, let browser = sharedDriveBrowsers[location.browserID],
              let shown = browser.displayed, shown.page.id == page.id else { throw GoogleDriveFailure.changed }
        switch destination {
        case .parent:
            guard page.canGoUp, let parent = page.browserPath.dropLast().last,
                  let route = browser.routes[parent.id] else { throw GoogleDriveFailure.unsupportedItem }
            return try await readSharedDrive(route, cursor: .init())
        case .child(let id):
            let item = try selectedSharedDriveFolder(id, in: shown)
            if shown.page.starredOnly {
                _ = try await inspectSharedDriveItem(id: id, in: page, additionalFields: "capabilities(canListChildren)")
                guard sharedDriveBrowsers[location.browserID]?.displayed?.page.id == page.id else {
                    throw GoogleDriveFailure.changed
                }
            }
            let ids = shown.route.trail.map(\.id) + [id]
            let existing = browser.routes.values.first { $0.trail.map(\.id) == ids }
            guard existing != nil || browser.routes.count < 128 else { throw GoogleDriveFailure.responseLimit }
            let child = GoogleDriveFolderLocation(browserID: location.browserID, id: existing?.location.id ?? UUID(), name: item.name)
            let trail = shown.route.trail + [.init(id: id, name: item.name, browserLocation: child)]
            return try await readSharedDrive(.init(location: child, trail: trail), cursor: .init())
        case .firstPage:
            return try await readSharedDrive(shown.route, cursor: .init(namePrefix: shown.cursor.namePrefix, starredOnly: shown.cursor.starredOnly))
        case .currentPage: return try await readSharedDrive(shown.route, cursor: shown.cursor)
        case .previousPage: return try await readSharedDrive(shown.route, cursor: shown.cursor.previous())
        case .nextPage:
            guard let next = shown.nextPageToken else { throw GoogleDriveFailure.unsupportedItem }
            return try await readSharedDrive(shown.route, cursor: shown.cursor.next(next))
        case .namePrefix(let name):
            guard !shown.route.trail.isEmpty, Self.validNamePrefix(name) else { throw GoogleDriveFailure.unsupportedItem }
            return try await readSharedDrive(shown.route, cursor: .init(namePrefix: name, starredOnly: shown.cursor.starredOnly))
        case .clearNameSearch:
            guard shown.cursor.namePrefix != nil else { throw GoogleDriveFailure.unsupportedItem }
            return try await readSharedDrive(shown.route, cursor: .init(starredOnly: shown.cursor.starredOnly))
        case .starredOnly(let starred):
            guard !shown.route.trail.isEmpty else { throw GoogleDriveFailure.unsupportedItem }
            return try await readSharedDrive(shown.route, cursor: .init(namePrefix: shown.cursor.namePrefix, starredOnly: starred))
        }
    }

    func readSharedDrive(_ route: SharedDriveRoute, cursor: FolderCursor, registering: [UUID: SharedDriveRoute] = [:],
                                 revealing match: GoogleDriveFolderNameMatch? = nil) async throws -> GoogleDriveFolderPage {
        let browserID = route.location.browserID
        guard pending == nil, let captured = connection, captured.grant.access == .account,
              let browser = sharedDriveBrowsers[browserID], browser.accountBinding == captured.binding,
              browser.pending == nil else { throw GoogleDriveFailure.changed }
        if let match, browser.displayed?.page.id != match.page || match.connection != generation { throw GoogleDriveFailure.changed }
        guard Set(browser.routes.keys).union(registering.keys).count <= 128 else { throw GoogleDriveFailure.responseLimit }
        let current = generation, attempt = UUID()
        sharedDriveBrowsers[browserID]?.pending = attempt
        defer {
            if sharedDriveBrowsers[browserID]?.pending == attempt { sharedDriveBrowsers[browserID]?.pending = nil }
        }
        func requireAttempt() throws {
            _ = try requireConnection(captured.binding, generation: current)
            guard sharedDriveBrowsers[browserID]?.pending == attempt else { throw CancellationError() }
        }
        let live = try await prepareConnection(captured, generation: current)
        try requireAttempt()
        let result: (items: [GoogleDriveSelectedItem], next: String?, incomplete: Bool)
        var records: [Metadata] = []
        var canCreateFolder = false
        var canUploadFile = false
        if let drive = route.trail.first, let folder = route.trail.last {
            let before = try await inspectSharedDrive(route.trail, grant: live.grant, requireAttempt: requireAttempt)
            let constraints = [cursor.namePrefix.map(Self.namePredicate), cursor.starredOnly ? "starred = true" : nil].compactMap { $0 }
            let fields = Self.sharedDriveFileFields + (cursor.starredOnly ? ",starred" : "")
            let response = try await listChildren(of: folder.id, constraints: constraints, fields: fields,
                token: cursor.token, grant: live.grant, sharedDriveID: drive.id)
            try requireAttempt()
            let after = try await inspectSharedDrive(route.trail, grant: live.grant, requireAttempt: requireAttempt)
            guard before.folderVersions == after.folderVersions else { throw GoogleDriveFailure.changed }
            let isUnfiltered = cursor.namePrefix == nil && !cursor.starredOnly
            let canWriteInFolder = isUnfiltered && before.canAddChildren && after.canAddChildren
            canCreateFolder = canWriteInFolder && route.trail.count < Self.maximumFolderDepth
            canUploadFile = canWriteInFolder && before.canDownload && after.canDownload
            let trail = Set(route.trail.map(\.id))
            let received = response.files ?? []
            records = received.filter { item in
                item.isVisible(to: .account) && item.isChild(of: folder.id, inSharedDrive: drive.id) && !trail.contains(item.id)
                    && (cursor.namePrefix.map { Self.name(item.name, startsWith: $0) } ?? true)
                    && (!cursor.starredOnly || item.starred == true)
            }
            let items = records.map { file in
                var item = file.sharedDriveListingItem(includingContent: true)
                if isUnfiltered {
                    item.renameWitness = file.renameObservation(inSharedDrive: drive.id, requiringPermission: true)
                    item.canCopyWithinSharedDrive = before.canDownload && after.canDownload
                        && file.canDuplicateFile && file.storedRevision(inSharedDrive: drive.id) != nil
                    item.canDuplicateWithinSharedDrive = canUploadFile && item.canCopyWithinSharedDrive
                }
                return item
            }
            result = (items, response.nextPageToken,
                      response.incompleteSearch == true || records.count != received.count)
        } else {
            result = try await readSharedDriveCatalog(cursor: cursor, grant: live.grant)
        }
        try requireAttempt()
        guard Set(result.items.map(\.id)).count == result.items.count,
              result.next.map(cursor.accepts) ?? true else { throw GoogleDriveFailure.changed }
        if let match {
            guard records.contains(where: { $0.id == match.id && $0.name.utf8.elementsEqual(match.name.utf8)
                && $0.isFolder == match.isFolder }) else { throw GoogleDriveFailure.changed }
        }
        let next = cursor.number < Int.max ? result.next : nil
        var page = GoogleDriveFolderPage(id: UUID(), path: [browser.catalog.name] + route.trail.map(\.name), items: result.items,
            number: cursor.number, canGoUp: !route.trail.isEmpty, canOpenChild: route.trail.count < Self.maximumFolderDepth,
            canAddChildren: false, canGoToPreviousPage: cursor.canGoBack, hasNextPage: next != nil,
            isIncomplete: result.incomplete || result.next != next)
        page.browserPath = [browser.catalog] + route.trail.compactMap(\.browserLocation)
        page.showsAccountDrive = true
        page.isSharedDriveBrowser = true
        page.sharedDriveID = route.trail.first?.id
        page.reconnectIdentity = .init(binding: live.binding)
        page.canCreateSharedDriveFolder = canCreateFolder
        page.canUploadFileToSharedDrive = canUploadFile
        page.accountDisplayName = live.accountDisplayName
        page.namePrefix = cursor.namePrefix
        page.starredOnly = cursor.starredOnly
        for (id, relative) in registering { sharedDriveBrowsers[browserID]?.routes[id] = relative }
        sharedDriveBrowsers[browserID]?.routes[route.location.id] = route
        sharedDriveBrowsers[browserID]?.displayed = .init(page: page, route: route,
            records: Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) }), cursor: cursor, nextPageToken: next)
        return page
    }

    static let sharedDriveFields = "id,name,hidden,capabilities(canListChildren,canAddChildren,canDownload)"
    static let sharedDriveFileFacts = "id,name,mimeType,trashed,driveId,parents,size,modifiedTime,version"
    static let itemStorageFields = "quotaBytesUsed,contentRestrictions(readOnly)"
    static let sharedDriveFileFields = sharedDriveFileFacts
        + ",sha256Checksum,headRevisionId,\(itemStorageFields),capabilities(canListChildren,canDownload,canReadRevisions,canRename,canCopy)"

    func readSharedDriveCatalog(cursor: FolderCursor, grant: Grant) async throws
        -> (items: [GoogleDriveSelectedItem], next: String?, incomplete: Bool) {
        struct Catalog: Decodable { let drives: [DriveMembership]?; let nextPageToken: String? }
        var query: [URLQueryItem] = [
            .init(name: "q", value: "hidden = false"), .init(name: "useDomainAdminAccess", value: "false"),
            .init(name: "pageSize", value: String(Self.folderPageSize)),
            .init(name: "fields", value: "nextPageToken,drives(\(Self.sharedDriveFields))")
        ]
        if let token = cursor.token { query.append(.init(name: "pageToken", value: token)) }
        let bytes = try await send(Self.driveURL("/drive/v3/drives", query: query), grant: grant, limit: 64 << 10)
        guard let listing = try? JSONDecoder().decode(Catalog.self, from: bytes),
              (listing.drives?.count ?? 0) <= Self.folderPageSize else { throw GoogleDriveFailure.responseLimit }
        let received = listing.drives ?? []
        let items = received.filter(\.isVisible).map { drive -> GoogleDriveSelectedItem in
            var item = GoogleDriveSelectedItem(id: drive.id, name: drive.name, byteCount: nil, textRepresentation: nil,
                canPreviewImage: false, isFolder: true, downloadableRevision: nil, workspaceExportRevision: nil)
            item.canEnterSharedDriveFolder = drive.capabilities?.canListChildren == true
            return item
        }
        return (items, listing.nextPageToken, items.count != received.count)
    }

    func observeSharedDrive(_ trail: [FolderComponent], grant: Grant, requireAttempt: () throws -> Void) async throws -> [String] {
        try await inspectSharedDrive(trail, grant: grant, requireAttempt: requireAttempt).folderVersions
    }

    func inspectSharedDrive(_ trail: [FolderComponent], grant: Grant,
                                    requireAttempt: () throws -> Void) async throws -> SharedDriveObservation {
        guard let root = trail.first, GoogleDriveDesktopPicker.validFileID(root.id) else { throw GoogleDriveFailure.changed }
        let driveURL = Self.driveURL("/drive/v3/drives/" + root.id, query: [
            .init(name: "fields", value: Self.sharedDriveFields), .init(name: "useDomainAdminAccess", value: "false")
        ])
        let driveBytes = try await send(driveURL, grant: grant, limit: 32 << 10)
        try requireAttempt()
        guard let drive = try? JSONDecoder().decode(DriveMembership.self, from: driveBytes), drive.isVisible,
              drive.id == root.id, drive.name.utf8.elementsEqual(root.name.utf8), drive.capabilities?.canListChildren == true else {
            throw GoogleDriveFailure.changed
        }
        var parent = root.id
        var versions: [String] = []
        var canAddChildren = drive.capabilities?.canAddChildren == true
        for expected in trail.dropFirst() {
            guard GoogleDriveDesktopPicker.validFileID(expected.id) else { throw GoogleDriveFailure.changed }
            let url = Self.fileURL(expected.id, query: [.init(name: "supportsAllDrives", value: "true"),
                .init(name: "fields", value: Self.sharedDriveFileFacts + ",capabilities(canListChildren,canAddChildren)")])
            let bytes = try await send(url, grant: grant, limit: 32 << 10)
            try requireAttempt()
            guard let file = try? JSONDecoder().decode(Metadata.self, from: bytes), file.isVisible(to: .account),
                  file.id == expected.id, file.isChild(of: parent, inSharedDrive: drive.id), file.isFolder,
                  file.name.utf8.elementsEqual(expected.name.utf8), file.capabilities?.canListChildren == true,
                  let version = file.sharedDriveVersion else {
                throw GoogleDriveFailure.changed
            }
            parent = file.id
            versions.append(version)
            canAddChildren = file.capabilities?.canAddChildren == true
        }
        return .init(folderVersions: versions, canAddChildren: canAddChildren, canDownload: drive.capabilities?.canDownload == true)
    }

    func accountCollectionPage(for page: GoogleDriveFolderPage) -> AccountCollectionPage? {
        guard let root = page.browserPath.last, let browser = accountCollections[root.browserID], browser.location == root,
              let displayed = browser.displayed, displayed.page.id == page.id else { return nil }
        return displayed
    }

    func navigateAccountCollection(from page: GoogleDriveFolderPage, to destination: GoogleDriveFolderPage.Destination)
        async throws -> GoogleDriveFolderPage {
        guard let shown = accountCollectionPage(for: page), let root = page.browserPath.last,
              let browser = accountCollections[root.browserID] else { throw GoogleDriveFailure.changed }
        let cursor: FolderCursor
        switch destination {
        case .firstPage: cursor = .init()
        case .currentPage: cursor = shown.cursor
        case .previousPage: cursor = try shown.cursor.previous()
        case .nextPage:
            guard let next = shown.nextPageToken else { throw GoogleDriveFailure.unsupportedItem }
            cursor = try shown.cursor.next(next)
        default: throw GoogleDriveFailure.unsupportedItem
        }
        return try await readAccountCollection(browser, cursor: cursor)
    }

    func readAccountCollection(_ browser: AccountCollectionBrowser, cursor: FolderCursor) async throws -> GoogleDriveFolderPage {
        let root = browser.location
        guard pending == nil, let captured = connection, captured.grant.access == .account,
              captured.binding == browser.accountBinding else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try check(generation: current)
        guard accountCollections[root.browserID]?.location == root else { throw GoogleDriveFailure.changed }
        let collection = browser.collection
        let fields = switch collection {
        case .sharedWithMe: MetadataUse.snapshot.fields + ",ownedByMe,driveId,sharedWithMeTime"
        case .starred: MetadataUse.snapshot.fields + ",driveId,starred"
        case .recent: MetadataUse.snapshot.fields + ",driveId,viewedByMeTime"
        case .trash: Self.trashItemFields
        }
        let orderBy = switch collection {
        case .recent: "viewedByMeTime desc,name_natural"
        case .sharedWithMe: "sharedWithMeTime desc,name_natural"
        case .starred, .trash: "folder,name_natural"
        }
        let response = try await listFiles(matching: collection.predicate, fields: fields, token: cursor.token, grant: connection.grant,
            orderBy: orderBy)
        try check(generation: current)
        guard accountCollections[root.browserID]?.location == root,
              collection != .trash || response.files != nil else { throw GoogleDriveFailure.changed }
        if let next = response.nextPageToken, !cursor.accepts(next) { throw GoogleDriveFailure.changed }
        let received = response.files ?? []
        let items = received.filter { $0.isMember(of: collection) }
        guard Set(items.map(\.id)).count == items.count else { throw GoogleDriveFailure.changed }
        let next = cursor.number < Int.max ? response.nextPageToken : nil
        var page = GoogleDriveFolderPage(id: UUID(), path: [root.name], items: items.map { $0.item(in: collection) },
            number: cursor.number, canGoUp: false, canOpenChild: false, canAddChildren: false,
            canGoToPreviousPage: cursor.canGoBack, hasNextPage: next != nil,
            isIncomplete: response.incompleteSearch == true || received.count != items.count || response.nextPageToken != next)
        page.browserPath = [root]
        page.showsAccountDrive = true
        page.reconnectIdentity = .init(binding: connection.binding)
        page.accountCollection = collection
        page.accountDisplayName = connection.accountDisplayName
        accountCollections[root.browserID]?.displayed = .init(page: page,
            records: Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) }), cursor: cursor, nextPageToken: next)
        return page
    }

    static let trashItemFields = "id,name,mimeType,size,modifiedTime,trashed,explicitlyTrashed,ownedByMe,shared,driveId,parents,version,headRevisionId,capabilities(canTrash,canUntrash)"

    public func observeTrashChange(_ action: GoogleDriveTrashAction, id: String,
                                   in page: GoogleDriveFolderPage) async throws -> GoogleDriveTrashSelection {
        guard pending == nil, let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        let baseline = try trashChangeBaseline(action, id: id, in: page, connection: captured, generation: current)
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        offeredTrashChange = nil
        let live = try await prepareConnection(captured, generation: current)
        let folder = try await observeTrashFolder(baseline.folderID, listing: baseline.listing, connection: live, generation: current)
        if action == .restore { try await requireVacantRestoreName(baseline.item.name, in: folder.id, grant: live.grant) }
        let fresh = try await observeTrashItem(id, grant: live.grant)
        guard fresh.matchesTrashBaseline(baseline.item, parent: folder.id, action: action) else { throw GoogleDriveFailure.changed }
        _ = try trashChangeBaseline(action, id: id, in: page, connection: live, generation: current)
        offeredTrashChange = attempt
        return .init(item: baseline.item, folder: folder, accountBinding: live.binding, page: page.id,
            session: current, id: attempt, action: action)
    }

    public func observeSharedDriveTrashRestore(_ row: GoogleDriveSharedTrashReport.Item,
                                                in page: GoogleDriveFolderPage) async throws -> GoogleDriveTrashSelection {
        guard let witness = row.restore, witness.page == page.id, witness.session == generation else {
            throw GoogleDriveFailure.changed
        }
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read) }
        try requireSharedTrashVisit(read, drive: witness.drive, parent: witness.parent)
        offeredTrashChange = nil
        let live = try await prepareConnection(read.connection, generation: read.generation)
        let parent = try await checkSharedDriveRestoreSource(witness.file, read: read, grant: live.grant)
        try Task.checkCancellation()
        offeredTrashChange = read.attempt
        return .init(item: .file(witness.file), folder: parent,
            accountBinding: live.binding, page: page.id, session: read.generation, id: read.attempt,
            action: .restore, sharedDriveID: witness.drive)
    }

    func restoreSharedDriveFile(_ selection: GoogleDriveTrashSelection, in page: GoogleDriveFolderPage,
                                        history: GoogleDriveTrashHistory) async throws -> GoogleDriveTrashOutcome {
        guard let drive = selection.sharedDriveID, page.id == selection.page, generation == selection.session,
              connection?.binding == selection.accountBinding, offeredTrashChange == selection.id,
              selection.action == .restore, case .file(let file) = selection.item else { throw GoogleDriveFailure.changed }
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read) }
        try requireSharedTrashVisit(read, drive: drive, parent: selection.folder.id)
        guard read.folder.name.utf8.elementsEqual(selection.folder.name.utf8) else {
            throw GoogleDriveFailure.changed
        }
        offeredTrashChange = nil
        let live = try await prepareConnection(read.connection, generation: read.generation)
        let intent = GoogleDriveTrashIntent(version: read.folder.id == drive ? 4 : 5, id: selection.id,
            accountBinding: live.binding, folderID: read.folder.id,
            item: selection.item, requestedAction: .restore, sharedDriveID: drive)
        let request = try trashChangeRequest(intent, grant: live.grant)
        let receipt = try await history.add(intent)
        do {
            guard try await checkSharedDriveRestoreSource(file, read: read, grant: live.grant) == selection.folder
            else { throw GoogleDriveFailure.changed }
            try Task.checkCancellation()
        } catch {
            if await Self.trashRecordRemains(receipt, history: history) { return .notSubmittedWithPendingRecord }
            throw error
        }
        _ = try? await transport.send(request, limit: 4_096)
        do {
            return try await verifySharedDriveRestore(receipt, read: read, grant: live.grant, history: history)
        } catch { return .needsReview }
    }

    func checkSharedDriveRestoreSource(_ file: GoogleDriveStoredFileRevision, read: SharedDriveRead,
                                               grant: Grant) async throws -> GoogleDriveTrashFolder {
        let trail = read.shown.route.trail
        let parent = try await inspectSharedDrive(trail, grant: grant) { try requireSharedDriveRead(read) }
        guard parent.canAddChildren else { throw GoogleDriveFailure.authorizationRefused }
        do { try await requireVacantSharedDriveName(file.name, in: read, grant: grant) }
        catch GoogleDriveFailure.copyNameTaken { throw GoogleDriveFailure.restoreNameTaken }
        let observed = try await observeSharedTrashItem(file.id, read: read, grant: grant)
        let confirmed = try await inspectSharedDrive(trail, grant: grant) { try requireSharedDriveRead(read) }
        guard confirmed.canAddChildren, confirmed.folderVersions == parent.folderVersions,
              observed.sharedTrashRevision(in: read.drive.id, parent: read.folder.id) == file,
              observed.name.utf8.elementsEqual(file.name.utf8), grant.isCurrent else { throw GoogleDriveFailure.changed }
        return .init(id: read.folder.id, name: read.folder.name, version: parent.folderVersions.last)
    }

    func requireSharedTrashVisit(_ read: SharedDriveRead, drive: String?, parent: String) throws {
        try requireSharedDriveRead(read)
        guard read.shown.page.namePrefix == nil, !read.shown.page.starredOnly,
              read.drive.id == drive, read.folder.id == parent else {
            throw GoogleDriveFailure.changed
        }
    }

    func observeSharedTrashItem(_ id: String, read: SharedDriveRead, grant: Grant) async throws -> Metadata {
        try requireSharedDriveRead(read)
        guard GoogleDriveDesktopPicker.validFileID(id) else { throw GoogleDriveFailure.changed }
        let url = Self.fileURL(id, query: [.init(name: "fields", value: Self.trashItemFields),
            .init(name: "supportsAllDrives", value: "true")])
        let bytes = try await send(url, grant: grant, limit: 32 << 10)
        try requireSharedDriveRead(read)
        guard let observed = try? JSONDecoder().decode(Metadata.self, from: bytes), observed.id == id,
              observed.isChild(of: read.folder.id, inSharedDrive: read.drive.id) else { throw GoogleDriveFailure.changed }
        return observed
    }

    func verifySharedDriveRestore(_ receipt: GoogleDriveTrashHistory.Reservation, read: SharedDriveRead,
                                          grant: Grant, history: GoogleDriveTrashHistory) async throws -> GoogleDriveTrashOutcome {
        let intent = receipt.intent
        try requireSharedTrashVisit(read, drive: intent.sharedDriveID, parent: intent.folderID)
        try Task.checkCancellation()
        guard intent.accountBinding == read.connection.binding, case .file(let file) = intent.item else {
            throw GoogleDriveFailure.changed
        }
        let trail = read.shown.route.trail
        let parent = try await observeSharedDrive(trail, grant: grant) { try requireSharedDriveRead(read) }
        let observed = try await observeSharedTrashItem(file.id, read: read, grant: grant)
        let confirmed = try await observeSharedDrive(trail, grant: grant) { try requireSharedDriveRead(read) }
        try Task.checkCancellation()
        guard confirmed == parent, let current = observed.storedRevision(inSharedDrive: read.drive.id, includingTrashed: true),
              current.hasSameStoredRevision(as: file), current.name.utf8.elementsEqual(file.name.utf8),
              current.version >= file.version else { return .needsReview }
        if observed.trashed, observed.explicitlyTrashed == true { return .earlierStateVisible }
        guard !observed.trashed, observed.explicitlyTrashed == false, current.version > file.version else { return .needsReview }
        return .requestedStateVisible(privateRecordPending: await Self.trashRecordRemains(receipt, history: history))
    }

    func trashChangeRequest(_ intent: GoogleDriveTrashIntent, grant: Grant) throws -> URLRequest {
        var query = [URLQueryItem(name: "fields", value: "id,trashed")]
        if intent.sharedDriveID != nil { query.append(.init(name: "supportsAllDrives", value: "true")) }
        var request = URLRequest(url: Self.fileURL(intent.item.id, query: query))
        request.httpMethod = "PATCH"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["trashed": intent.action.requestsTrash])
        return try authorized(request, grant: grant)
    }

    public func applyTrashChange(_ selection: GoogleDriveTrashSelection, in page: GoogleDriveFolderPage,
                                  history: GoogleDriveTrashHistory) async throws -> GoogleDriveTrashOutcome {
        if selection.sharedDriveID != nil { return try await restoreSharedDriveFile(selection, in: page, history: history) }
        guard pending == nil, let captured = connection, captured.binding == selection.accountBinding,
              page.id == selection.page, generation == selection.session, offeredTrashChange == selection.id else {
            throw GoogleDriveFailure.changed
        }
        let current = selection.session, action = selection.action
        let baseline = try trashChangeBaseline(action, id: selection.item.id, in: page, connection: captured, generation: current)
        guard baseline.folderID == selection.folder.id, baseline.item == selection.item else {
            throw GoogleDriveFailure.changed
        }
        offeredTrashChange = nil
        pending = selection.id
        defer { if pending == selection.id { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        let intent = GoogleDriveTrashIntent(version: selection.isFolder ? 3 : 2, id: selection.id, accountBinding: live.binding,
            folderID: selection.folder.id, item: selection.item, requestedAction: action)
        let authorizedRequest = try trashChangeRequest(intent, grant: live.grant)
        _ = try trashChangeBaseline(action, id: intent.item.id, in: page, connection: live, generation: current)
        let receipt = try await history.add(intent)
        do {
            let folder = try await observeTrashFolder(intent.folderID, listing: baseline.listing, connection: live, generation: current)
            guard folder == selection.folder, folder.name.utf8.elementsEqual(selection.folder.name.utf8) else {
                throw GoogleDriveFailure.changed
            }
            if action == .restore { try await requireVacantRestoreName(intent.item.name, in: intent.folderID, grant: live.grant) }
            let latest = try await observeTrashItem(intent.item.id, grant: live.grant)
            guard latest.matchesTrashBaseline(intent.item, parent: intent.folderID, action: action), live.grant.isCurrent else {
                throw GoogleDriveFailure.changed
            }
            _ = try trashChangeBaseline(action, id: intent.item.id, in: page, connection: live, generation: current)
            try Task.checkCancellation()
        } catch {
            if await Self.trashRecordRemains(receipt, history: history) { return .notSubmittedWithPendingRecord }
            throw error
        }

        _ = try? await transport.send(authorizedRequest, limit: 4_096)
        do {
            return try await verifyRecordedTrashChange(receipt, in: page, connection: live, generation: current, history: history)
        } catch { return .needsReview }
    }

    public func verifyTrashChange(_ review: GoogleDriveTrashReview, in page: GoogleDriveFolderPage,
                                   history: GoogleDriveTrashHistory) async throws -> GoogleDriveTrashOutcome {
        guard pending == nil, let captured = connection, captured.binding == review.intent.accountBinding else {
            throw GoogleDriveFailure.accountChanged
        }
        if review.intent.sharedDriveID != nil {
            let read = try beginSharedDriveRead(in: page)
            defer { finishSharedDriveRead(read) }
            try requireSharedTrashVisit(read, drive: review.intent.sharedDriveID, parent: review.intent.folderID)
            let receipt = try await history.reserveReview(review)
            let live = try await prepareConnection(captured, generation: read.generation)
            return try await verifySharedDriveRestore(receipt, read: read, grant: live.grant, history: history)
        }
        let current = generation, attempt = UUID()
        _ = try trashReviewVisit(review.intent, in: page, connection: captured, generation: current)
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let receipt = try await history.reserveReview(review)
        let live = try await prepareConnection(captured, generation: current)
        return try await verifyRecordedTrashChange(receipt, in: page, connection: live, generation: current, history: history)
    }

    func verifyRecordedTrashChange(_ receipt: GoogleDriveTrashHistory.Reservation, in page: GoogleDriveFolderPage,
                                           connection: Connection, generation current: UUID, history: GoogleDriveTrashHistory)
        async throws -> GoogleDriveTrashOutcome {
        try Task.checkCancellation()
        let intent = receipt.intent
        let listing = try trashReviewVisit(intent, in: page, connection: connection, generation: current)
        _ = try await observeTrashFolder(intent.folderID, listing: listing, connection: connection, generation: current)
        let observed = try await observeTrashItem(intent.item.id, grant: connection.grant)
        _ = try trashReviewVisit(intent, in: page, connection: connection, generation: current)
        try Task.checkCancellation()
        guard let item = observed.ownedTrashWitness, item.identifiesSameItem(as: intent.item),
              observed.parents == [intent.folderID], item.name.utf8.elementsEqual(intent.item.name.utf8),
              item.version >= intent.item.version else { return .needsReview }
        let requested = intent.action.requestsTrash
        if observed.trashed != requested && (observed.trashed ? observed.explicitlyTrashed == true : observed.explicitlyTrashed != true) {
            return .earlierStateVisible
        }
        guard observed.trashed == requested, observed.explicitlyTrashed == requested,
              item.version > intent.item.version else { return .needsReview }
        return .requestedStateVisible(privateRecordPending: await Self.trashRecordRemains(receipt, history: history))
    }

    static func trashRecordRemains(_ receipt: GoogleDriveTrashHistory.Reservation, history: GoogleDriveTrashHistory) async -> Bool {
        let job = Task.detached(priority: .utility) { try await history.retire(receipt) }
        return (try? await job.value) == nil
    }

    func trashChangeBaseline(_ action: GoogleDriveTrashAction, id: String, in page: GoogleDriveFolderPage,
                                     connection: Connection, generation current: UUID) throws
        -> (item: GoogleDriveTrashWitness, folderID: String, listing: FolderListing?) {
        if action == .restore {
            let shown = try requireTrashVisit(page, account: connection.binding, generation: current)
            guard let row = shown.records[id], let parent = row.restorableParent,
                  let item = row.ownedTrashWitness else { throw GoogleDriveFailure.unsupportedItem }
            return (item, parent, nil)
        }
        _ = try requireConnection(connection.binding, generation: current)
        guard page.showsAccountDrive, connection.grant.access == .account, !page.isSharedDriveBrowser,
              !page.isAccountCollection, page.namePrefix == nil, !page.starredOnly else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let selected = try itemForRead(id: id, in: page, connection: connection)
        guard let listing = selected.folder, listing.current.browserLocation != nil, listing.destination != nil,
              let item = selected.item.trashWitness else { throw GoogleDriveFailure.unsupportedItem }
        return (item, listing.current.id, listing)
    }

    func trashReviewVisit(_ intent: GoogleDriveTrashIntent, in page: GoogleDriveFolderPage,
                                  connection: Connection, generation current: UUID) throws -> FolderListing? {
        guard connection.binding == intent.accountBinding else { throw GoogleDriveFailure.accountChanged }
        if page.isTrash {
            _ = try requireTrashVisit(page, account: intent.accountBinding, generation: current)
            return nil
        }
        _ = try requireConnection(intent.accountBinding, generation: current)
        guard intent.action == .moveToTrash, !page.isSharedDriveBrowser, !page.isReadOnlyCollection,
              try accountCopyFolder(in: page, connection: connection)?.id == intent.folderID,
              let listing = listing(for: page) else { throw GoogleDriveFailure.changed }
        try checkFolderSelection(listing, generation: current)
        return listing
    }

    func requireTrashVisit(_ page: GoogleDriveFolderPage, account: Data, generation current: UUID) throws -> AccountCollectionPage {
        let live = try requireConnection(account, generation: current)
        guard page.isTrash, live.grant.access == .account, let location = page.browserPath.last,
              let browser = accountCollections[location.browserID], browser.collection == .trash, browser.accountBinding == account,
              let shown = accountCollectionPage(for: page) else { throw GoogleDriveFailure.changed }
        return shown
    }

    func observeTrashFolder(_ id: String, listing: FolderListing?, connection: Connection,
                                    generation current: UUID) async throws -> GoogleDriveTrashFolder {
        let folder: Metadata
        if let listing {
            guard let observed = try await validateBrowserRoute(listing, connection: connection, generation: current) else {
                throw GoogleDriveFailure.changed
            }
            folder = observed
        } else {
            folder = try await metadata(id, grant: connection.grant, for: .listFolder)
        }
        guard folder.id == id, folder.canCreateDraft, let version = folder.sharedDriveVersion else {
            throw GoogleDriveFailure.authorizationRefused
        }
        return .init(id: id, name: folder.name, version: version)
    }

    func observeTrashItem(_ id: String, grant: Grant) async throws -> Metadata {
        guard grant.access == .account, GoogleDriveDesktopPicker.validFileID(id) else { throw GoogleDriveFailure.changed }
        let data = try await send(Self.fileURL(id, query: [.init(name: "fields", value: Self.trashItemFields)]), grant: grant, limit: 32 << 10)
        guard let result = try? JSONDecoder().decode(Metadata.self, from: data), result.id == id, result.ownedTrashWitness != nil else {
            throw GoogleDriveFailure.changed
        }
        return result
    }

    func requireVacantRestoreName(_ name: String, in folderID: String, grant: Grant) async throws {
        do { try await requireVacantOwnedItemName(name, in: folderID, grant: grant) }
        catch GoogleDriveFailure.copyNameTaken { throw GoogleDriveFailure.restoreNameTaken }
    }

    public static func validNamePrefix(_ name: String) -> Bool {
        (1...256).contains(name.utf8.count) && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    func listing(for page: GoogleDriveFolderPage) -> FolderListing? {
        if let location = page.browserPath.last {
            guard let shown = browsers[location.browserID]?.displayed, shown.page.id == page.id else { return nil }
            return shown
        }
        return folder?.page.id == page.id ? folder : nil
    }

    func browserLocation(of path: FolderPath, in browserID: UUID, under browser: BrowserFolders,
                                 namedFrom shown: FolderListing) throws -> GoogleDriveFolderLocation {
        let saved = Self.existingPathID(for: path, in: browser.paths)
        guard saved != nil || browser.paths.count < 128 else { throw GoogleDriveFailure.responseLimit }
        let name = if path.id == shown.current.id { shown.current.name }
            else if let parent = shown.ancestors.last, parent.id == path.id { parent.name }
            else { shown.page.items.first { $0.id == path.id }?.name ?? "Google Drive" }
        return .init(browserID: browserID, id: saved ?? UUID(), name: name)
    }

    static func existingPathID(for path: FolderPath, in paths: [UUID: FolderPath]) -> UUID? {
        let ids = path.ancestors.map(\.id)
        return paths.first { $0.value.id == path.id && $0.value.ancestors.map(\.id) == ids }?.key
    }

    func readBrowserFolder(_ location: GoogleDriveFolderLocation, path: FolderPath, cursor: FolderCursor,
                                   browser: BrowserFolders, connection: Connection,
                                   generation current: UUID, registering relatedPaths: [UUID: FolderPath] = [:],
                                   recheckingSelection: (() async throws -> Void)? = nil) async throws -> GoogleDriveFolderPage {
        guard browser.pending == nil else { throw GoogleDriveFailure.serviceUnavailable }
        let attempt = UUID()
        browsers[location.browserID]?.pending = attempt
        defer {
            if browsers[location.browserID]?.pending == attempt { browsers[location.browserID]?.pending = nil }
        }
        func requireAttempt() throws {
            try check(generation: current)
            guard browsers[location.browserID]?.pending == attempt else { throw CancellationError() }
        }
        let connection = try await prepareConnection(connection, generation: current)
        try requireAttempt()
        let ancestors = try await browserAncestors(path.ancestors, selectedParent: browser.selectedParent,
            connection: connection, generation: current, checkRoute: requireAttempt).components
        try requireAttempt()
        let observed = try await observeFolderPage(path.id, ancestors: ancestors, cursor: cursor,
            connection: connection, generation: current, browserLocation: location, selectedParent: browser.selectedParent)
        var finalRoute = path.ancestors
        var expectedRoute = ancestors
        if let recheckingSelection {
            try await recheckingSelection()
            try requireAttempt()
            finalRoute.append(observed.current)
            expectedRoute.append(observed.current)
        }
        let final = try await browserAncestors(finalRoute, selectedParent: browser.selectedParent,
            connection: connection, generation: current, checkRoute: requireAttempt).components
        guard final == expectedRoute,
              recheckingSelection == nil || final.map({ Data($0.name.utf8) }) == expectedRoute.map({ Data($0.name.utf8) }) else {
            throw GoogleDriveFailure.changed
        }
        try check(generation: current)
        guard var active = browsers[location.browserID], active.pending == attempt else { throw CancellationError() }
        active.paths.merge(relatedPaths) { existing, _ in existing }
        active.paths[location.id] = path
        guard active.paths.count <= 128 else { throw GoogleDriveFailure.responseLimit }
        active.displayed = observed
        browsers[location.browserID] = active
        return observed.page
    }

    func browserAncestors(_ trail: [FolderComponent], selectedParent: String?, connection: Connection,
                                  generation current: UUID, checkRoute: () throws -> Void = {}) async throws
        -> (components: [FolderComponent], finalFolder: Metadata?) {
        var ancestors: [FolderComponent] = []
        var parent = selectedParent
        var finalFolder: Metadata?
        for prior in trail {
            let folder = try await metadata(prior.id, grant: connection.grant, for: .listFolder, in: parent)
            try check(generation: current)
            try checkRoute()
            guard folder.isFolder, folder.driveId == nil, let location = prior.browserLocation else {
                throw GoogleDriveFailure.changed
            }
            let named = GoogleDriveFolderLocation(browserID: location.browserID, id: location.id, name: folder.name)
            ancestors.append(.init(id: folder.id, name: folder.name, browserLocation: named))
            parent = folder.id
            finalFolder = folder
        }
        return (ancestors, finalFolder)
    }

    public func returnToChosenFiles(from page: GoogleDriveFolderPage) throws -> [GoogleDriveSelectedItem] {
        guard folder?.page.id == page.id, let connection, pending == nil else { throw GoogleDriveFailure.changed }
        folder = nil
        return connection.items
    }

    func observeFolderPage(_ id: String, ancestors: [FolderComponent], cursor: FolderCursor,
                                   connection: Connection, generation current: UUID,
                                   browserLocation: GoogleDriveFolderLocation? = nil, selectedParent: String? = nil) async throws -> FolderListing {
        let grant = connection.grant
        let parent = ancestors.last?.id ?? selectedParent
        let before = try await metadata(id, grant: grant, for: .listFolder, in: parent)
        try check(generation: current)
        guard before.isFolder, before.driveId == nil, let version = before.version, !version.isEmpty else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let listsFileActions = grant.access == .account && cursor.namePrefix == nil && !cursor.starredOnly
        let shortcutFields = grant.access == .account ? ",shortcutDetails(targetId,targetMimeType)" : ""
        let rowFields = (listsFileActions ? MetadataUse.fileActionListing : .snapshot).fields
            + ",parents,driveId,starred,folderColorRgb,\(Self.itemStorageFields)" + shortcutFields
        let constraints = [cursor.namePrefix.map(Self.namePredicate), cursor.starredOnly ? "starred = true" : nil].compactMap { $0 }
        let response = try await listChildren(of: id, constraints: constraints, fields: rowFields, token: cursor.token, grant: grant)
        try check(generation: current)
        if let token = response.nextPageToken {
            guard cursor.accepts(token) else { throw GoogleDriveFailure.changed }
        }
        let rows = try Self.checkedChildren(response, of: id, access: grant.access) { row in
            (!cursor.starredOnly || row.starred == true)
                && (cursor.namePrefix.map { Self.name(row.name, startsWith: $0) } ?? true)
        }
        let after = try await metadata(id, grant: grant, for: .listFolder, in: parent)
        try check(generation: current)
        guard after.isFolder, after.driveId == nil, after.version == version, after.name == before.name else {
            throw GoogleDriveFailure.changed
        }
        let hasNextPage = response.nextPageToken != nil && cursor.number < Int.max
        let destination = cursor.namePrefix == nil && !cursor.starredOnly && after.canCreateDraft
            ? GoogleDriveCopyDestination(name: after.name, fileID: id, version: version,
                                         accountBinding: connection.binding, session: current, allowsPublication: true) : nil
        let location = browserLocation.map { GoogleDriveFolderLocation(browserID: $0.browserID, id: $0.id, name: after.name) }
        let items = rows.map { row in
            var item = row.item
            if grant.access == .account { item.shortcutTarget = row.shortcutTarget }
            if listsFileActions {
                if item.workspaceKind != .shortcut { item.sharingVersion = row.sharedDriveVersion }
                item.folderColorRevision = row.folderColorRevision
                item.offersPrivateFolderCopy = row.isFolder && row.hasPrivateCopyAccess
                item.offersPrivateFileCopy = row.hasPrivateCopyAccess && item.downloadableRevision != nil
                item.offersPrivateWorkspacePaneCopy = row.hasPrivateCopyAccess && item.officeExport != nil
                item.renameWitness = row.renameObservation(requiringPermission: true)
                if destination != nil, location != nil {
                    item.trashWitness = row.trashObservation
                    item.moveWitness = row.moveObservation
                }
            }
            return item
        }
        var page = GoogleDriveFolderPage(id: UUID(), path: ancestors.map(\.name) + [after.name], items: items,
            number: cursor.number, canGoUp: !ancestors.isEmpty, canOpenChild: ancestors.count + 1 < Self.maximumFolderDepth,
            canAddChildren: destination != nil, canGoToPreviousPage: cursor.canGoBack, hasNextPage: hasNextPage,
            isIncomplete: response.incompleteSearch == true || (response.nextPageToken != nil && !hasNextPage))
        page.showsAccountDrive = grant.access == .account
        if page.showsAccountDrive { page.reconnectIdentity = .init(binding: connection.binding) }
        page.accountDisplayName = connection.accountDisplayName
        page.accountStorage = connection.accountStorage
        page.accountNickname = connection.accountNickname
        page.namePrefix = cursor.namePrefix
        page.starredOnly = cursor.starredOnly
        if let location { page.browserPath = ancestors.compactMap(\.browserLocation) + [location] }
        return .init(page: page, ancestors: ancestors, current: .init(id: id, name: after.name, browserLocation: location),
                     cursor: cursor, nextPageToken: response.nextPageToken, destination: destination)
    }

    func listChildren(of id: String, constraints: [String], fields: String, token: String?, grant: Grant,
                              sharedDriveID: String? = nil) async throws -> ChildPage {
        guard GoogleDriveDesktopPicker.validFileID(id) else { throw GoogleDriveFailure.changed }
        let predicate = (["'\(id)' in parents", "trashed = false"] + constraints).joined(separator: " and ")
        return try await listFiles(matching: predicate, fields: fields, token: token, grant: grant, sharedDriveID: sharedDriveID)
    }

    func listFiles(matching predicate: String, fields: String, token: String?, grant: Grant,
                           sharedDriveID: String? = nil, orderBy: String = "folder,name_natural") async throws -> ChildPage {
        var query: [URLQueryItem] = [
            .init(name: "q", value: predicate), .init(name: "spaces", value: "drive"),
            .init(name: "corpora", value: sharedDriveID == nil ? "user" : "drive"),
            .init(name: "orderBy", value: orderBy), .init(name: "pageSize", value: String(Self.folderPageSize)),
            .init(name: "fields", value: "nextPageToken,incompleteSearch,files(\(fields))"),
        ]
        if let sharedDriveID {
            guard grant.access == .account, GoogleDriveDesktopPicker.validFileID(sharedDriveID) else {
                throw GoogleDriveFailure.unsupportedItem
            }
            query += [.init(name: "driveId", value: sharedDriveID), .init(name: "supportsAllDrives", value: "true"),
                      .init(name: "includeItemsFromAllDrives", value: "true")]
        }
        if let token { query.append(.init(name: "pageToken", value: token)) }
        let data = try await send(Self.driveURL("/drive/v3/files", query: query), grant: grant, limit: 128 << 10)
        guard let response = try? JSONDecoder().decode(ChildPage.self, from: data),
              (response.files?.count ?? 0) <= Self.folderPageSize else { throw GoogleDriveFailure.responseLimit }
        return response
    }

    static func checkedChildren(_ page: ChildPage, of parent: String, access: Access, sharedDrive: String? = nil,
                                        matching: (Metadata) -> Bool = { _ in true }) throws -> [Metadata] {
        let rows = (page.files ?? []).filter { file in
            guard file.isVisible(to: access), file.id != parent else { return false }
            let matchesParent = if let sharedDrive { file.isChild(of: parent, inSharedDrive: sharedDrive) } else { file.isChild(of: parent) }
            return matchesParent && matching(file)
        }
        guard Set(rows.map(\.id)).count == rows.count else { throw GoogleDriveFailure.changed }
        return rows
    }

    static func namePredicate(_ prefix: String) -> String {
        "name contains '\(escapedQueryText(prefix))'"
    }

    static func escapedQueryText(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }

    static func name(_ name: String, startsWith prefix: String) -> Bool {
        name.range(of: prefix, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// Metadata only. Search one checked tab visit, with the same provider
    /// parent and grant checks used by ordinary folder views.
    public func findNamesInFolderTree(startingWith prefix: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderNameReport {
        guard Self.validNamePrefix(prefix) else { throw GoogleDriveFailure.changed }
        if page.isSharedDriveBrowser {
            let shared = try beginSharedDriveRead(in: page)
            defer { finishSharedDriveRead(shared) }
            let live = try await prepareConnection(shared.connection, generation: shared.generation)
            return try await findNames(startingWith: prefix, in: page, source: .shared(shared, live))
        }
        guard let origin = listing(for: page), origin.current.browserLocation != nil,
              let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        let connection = try await prepareConnection(captured, generation: current)
        return try await findNames(startingWith: prefix, in: page, source: .personal(origin, connection, generation: current))
    }

    func findNames(startingWith prefix: String, in page: GoogleDriveFolderPage, source: DriveNameSearch) async throws
        -> GoogleDriveFolderNameReport {
        let deadline = ContinuousClock.now + .seconds(20)
        let folderLimit = 12, matchLimit = 96
        var pagesRemaining = 24, foldersChecked = 0, incomplete = false
        var pending: [[GoogleDriveFolderNameMatch.Segment]] = [[]]
        var knownFolders: Set<String> = [source.folder.id]
        var matches: [GoogleDriveFolderNameMatch] = []
        var seenMatches: Set<String> = [], repeatedMatches: Set<String> = []
        let nameFilter = Self.namePredicate(prefix) + (page.starredOnly ? " and starred = true" : "")
        let constraints = ["(mimeType = 'application/vnd.google-apps.folder' or (\(nameFilter)))"]
        let sharedRoot: DriveSearchFolder? = if source.sharedDriveID != nil { try await observeSearchFolder([], source: source) } else { nil }

        while !pending.isEmpty, pagesRemaining > 0, .now < deadline, matches.count < matchLimit {
            try checkSearchVisit(source)
            let trail = pending.removeFirst()
            let branch: (rows: [Metadata], incomplete: Bool)
            do {
                branch = try await searchBranch(trail, source: source, constraints: constraints, deadline: deadline,
                    pagesRemaining: &pagesRemaining)
            } catch GoogleDriveFailure.changed where !trail.isEmpty {
                incomplete = true
                continue
            } catch GoogleDriveFailure.unsupportedItem where !trail.isEmpty {
                incomplete = true
                continue
            }
            foldersChecked += 1
            incomplete = incomplete || branch.incomplete
            for row in branch.rows {
                if row.isFolder {
                    if (source.sharedDriveID == nil || row.capabilities?.canListChildren == true),
                       knownFolders.count < folderLimit, source.depth + trail.count < Self.maximumFolderDepth,
                       knownFolders.insert(row.id).inserted {
                        pending.append(trail + [.init(id: row.id, name: row.name)])
                    } else { incomplete = true }
                }
                guard (!page.starredOnly || row.starred == true), Self.name(row.name, startsWith: prefix) else { continue }
                guard seenMatches.insert(row.id).inserted else {
                    incomplete = true
                    repeatedMatches.insert(row.id)
                    continue
                }
                guard matches.count < matchLimit else { incomplete = true; continue }
                matches.append(.init(id: row.id, name: row.name, isFolder: row.isFolder, page: page.id, connection: source.generation,
                    trail: trail, prefix: prefix))
            }
        }
        switch source {
        case .personal(let origin, let live, let current):
            try await validateBrowserRoute(origin, connection: live, generation: current)
        case .shared:
            guard try await observeSearchFolder([], source: source) == sharedRoot else { throw GoogleDriveFailure.changed }
        }
        return .init(matches: matches.filter { !repeatedMatches.contains($0.id) }, foldersChecked: foldersChecked,
                     isIncomplete: incomplete || !pending.isEmpty)
    }

    func searchBranch(_ trail: [GoogleDriveFolderNameMatch.Segment], source: DriveNameSearch,
                              constraints: [String], deadline: ContinuousClock.Instant, pagesRemaining: inout Int)
        async throws -> (rows: [Metadata], incomplete: Bool) {
        let before = try await observeSearchFolder(trail, source: source)
        var cursor = FolderCursor(), incomplete = false, rows: [Metadata] = []
        var fields = "id,name,mimeType,parents,driveId,trashed,isAppAuthorized,starred"
        if source.sharedDriveID != nil { fields += ",capabilities(canListChildren)" }
        while pagesRemaining > 0, .now < deadline {
            pagesRemaining -= 1
            let page = try await listChildren(of: before.id, constraints: constraints, fields: fields,
                token: cursor.token, grant: source.grant, sharedDriveID: source.sharedDriveID)
            try checkSearchVisit(source)
            let checked = try Self.checkedChildren(page, of: before.id, access: source.grant.access, sharedDrive: source.sharedDriveID)
            if source.sharedDriveID != nil, checked.count != (page.files?.count ?? 0) { incomplete = true }
            rows += checked
            incomplete = incomplete || page.incompleteSearch == true
            guard let next = page.nextPageToken else {
                guard try await observeSearchFolder(trail, source: source) == before else { throw GoogleDriveFailure.changed }
                return (rows, incomplete)
            }
            guard cursor.accepts(next) else { throw GoogleDriveFailure.changed }
            cursor = try cursor.next(next)
        }
        guard try await observeSearchFolder(trail, source: source) == before else { throw GoogleDriveFailure.changed }
        return (rows, true)
    }

    func checkSearchVisit(_ source: DriveNameSearch) throws {
        switch source {
        case .personal(let origin, _, let current): try checkFolderSelection(origin, generation: current)
        case .shared(let read, _): try requireSharedDriveRead(read)
        }
    }

    func observeSearchFolder(_ trail: [GoogleDriveFolderNameMatch.Segment], source: DriveNameSearch,
                                     requiringPrivateCopy: Bool = false) async throws -> DriveSearchFolder {
        switch source {
        case .personal(let origin, let live, let current):
            let folder = try await searchFolder(trail, from: origin, connection: live, generation: current,
                requiringPrivateCopy: requiringPrivateCopy)
            guard let version = folder.version, !version.isEmpty else { throw GoogleDriveFailure.changed }
            return .init(id: folder.id, name: folder.name, versions: [version])
        case .shared(let read, let live):
            guard !requiringPrivateCopy else { throw GoogleDriveFailure.folderCopyToNextcloudUnavailable }
            let full = read.shown.route.trail + trail.map { FolderComponent(id: $0.id, name: $0.name) }
            guard let folder = full.last, Set(full.map(\.id)).count == full.count else { throw GoogleDriveFailure.changed }
            try requireSharedDriveRead(read)
            let versions = try await observeSharedDrive(full, grant: live.grant) { try requireSharedDriveRead(read) }
            return .init(id: folder.id, name: folder.name, versions: versions)
        }
    }

    func searchFolder(_ trail: [GoogleDriveFolderNameMatch.Segment], from origin: FolderListing,
                              connection: Connection, generation current: UUID, requiringPrivateCopy: Bool = false) async throws -> Metadata {
        guard var folder = try await validateBrowserRoute(origin, connection: connection, generation: current) else {
            throw GoogleDriveFailure.changed
        }
        for segment in trail {
            let child = try await metadata(segment.id, grant: connection.grant,
                for: requiringPrivateCopy ? .folderCopySource : .listFolder, in: folder.id)
            try checkFolderSelection(origin, generation: current)
            guard child.isFolder, child.name.utf8.elementsEqual(segment.name.utf8) else { throw GoogleDriveFailure.changed }
            if requiringPrivateCopy {
                guard child.hasPrivateCopyAccess, child.capabilities?.canListChildren == true
                else { throw GoogleDriveFailure.folderCopyToNextcloudUnavailable }
            }
            folder = child
        }
        return folder
    }

    public func revealContainingFolder(of match: GoogleDriveFolderNameMatch, in page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderPage {
        if page.isSharedDriveBrowser {
            let (route, ancestors) = try await prepareSharedDriveReveal(match, in: page)
            let prefix = Self.validNamePrefix(match.name) ? match.name : match.prefix
            return try await readSharedDrive(route, cursor: .init(namePrefix: prefix, starredOnly: page.starredOnly),
                registering: ancestors, revealing: match)
        }
        let current = generation
        guard match.connection == current, match.page == page.id,
              let origin = listing(for: page), let root = origin.current.browserLocation, let captured = connection,
              let browser = browsers[root.browserID], browser.accountBinding == captured.binding else { throw GoogleDriveFailure.changed }
        let connection = try await prepareConnection(captured, generation: current)
        let containing = try await searchFolder(match.trail, from: origin, connection: connection, generation: current)
        let item = try await metadata(match.id, grant: connection.grant, for: .star, in: containing.id)
        try checkFolderSelection(origin, generation: current)
        guard item.name.utf8.elementsEqual(match.name.utf8), item.isFolder == match.isFolder,
              !page.starredOnly || item.starred == true else { throw GoogleDriveFailure.changed }

        var location = root
        var path = FolderPath(id: origin.current.id, ancestors: origin.ancestors)
        var prior = origin.current
        var relatedPaths: [UUID: FolderPath] = [:]
        for segment in match.trail {
            path = .init(id: segment.id, ancestors: path.ancestors + [prior])
            let routeID = Self.existingPathID(for: path, in: browser.paths) ?? UUID()
            location = .init(browserID: root.browserID, id: routeID, name: segment.name)
            relatedPaths[routeID] = path
            prior = .init(id: path.id, name: segment.name, browserLocation: location)
        }
        let prefix = Self.validNamePrefix(match.name) ? match.name : match.prefix
        return try await readBrowserFolder(location, path: path, cursor: .init(namePrefix: prefix, starredOnly: page.starredOnly),
            browser: browser, connection: connection, generation: current, registering: relatedPaths)
    }

    func prepareSharedDriveReveal(_ match: GoogleDriveFolderNameMatch, in page: GoogleDriveFolderPage)
        async throws -> (SharedDriveRoute, [UUID: SharedDriveRoute]) {
        guard match.connection == generation, match.page == page.id, GoogleDriveDesktopPicker.validFileID(match.id) else {
            throw GoogleDriveFailure.changed
        }
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read) }
        let live = try await prepareConnection(read.connection, generation: read.generation)
        let search = DriveNameSearch.shared(read, live)
        let before = try await observeSearchFolder(match.trail, source: search)
        let fields = Self.sharedDriveFileFacts + (page.starredOnly ? ",starred" : "")
        let url = Self.fileURL(match.id, query: [
            .init(name: "supportsAllDrives", value: "true"), .init(name: "fields", value: fields),
        ])
        let bytes = try await send(url, grant: live.grant, limit: 32 << 10)
        try requireSharedDriveRead(read)
        guard let item = try? JSONDecoder().decode(Metadata.self, from: bytes), item.isVisible(to: .account),
              item.id == match.id, item.name.utf8.elementsEqual(match.name.utf8), item.isFolder == match.isFolder,
              item.isChild(of: before.id, inSharedDrive: read.drive.id),
              !page.starredOnly || item.starred == true else { throw GoogleDriveFailure.changed }
        guard try await observeSearchFolder(match.trail, source: search) == before,
              let browser = sharedDriveBrowsers[read.browserID] else { throw GoogleDriveFailure.changed }
        var route = read.shown.route
        var additions: [UUID: SharedDriveRoute] = [:]
        for segment in match.trail {
            let ids = route.trail.map(\.id) + [segment.id]
            let existing = browser.routes.values.first { $0.trail.map(\.id) == ids }
            let location = GoogleDriveFolderLocation(browserID: read.browserID, id: existing?.location.id ?? UUID(), name: segment.name)
            route = .init(location: location, trail: route.trail + [.init(id: segment.id, name: segment.name, browserLocation: location)])
            additions[location.id] = route
        }
        return (route, additions)
    }

    struct CollectionReadSelection: Sendable {
        let page: GoogleDriveFolderPage
        let row: Metadata
        let collection: GoogleDriveAccountCollection
    }
    struct FileReadSelection: Sendable {
        let item: GoogleDriveSelectedItem
        let folder: FolderListing?
        var collection: CollectionReadSelection? = nil
        var parent: String? { folder?.current.id }
        func presenting(_ fresh: Metadata) -> GoogleDriveSelectedItem {
            if let collection { return fresh.item(in: collection.collection) }
            return fresh.item
        }
    }

    func itemForRead(id: String, in page: GoogleDriveFolderPage?,
                             connection: Connection, allowingCollection: Bool = false) throws -> FileReadSelection {
        if let page {
            if let collection = page.accountCollection {
                guard allowingCollection, page.isReadOnlyCollection, connection.grant.access == .account,
                      let root = page.browserPath.last,
                      accountCollections[root.browserID]?.accountBinding == connection.binding,
                      let row = accountCollectionPage(for: page)?.records[id] else { throw GoogleDriveFailure.changed }
                return .init(item: row.item(in: collection), folder: nil,
                    collection: .init(page: page, row: row, collection: collection))
            }
            guard let folder = listing(for: page),
                  let item = folder.page.items.first(where: { $0.id == id }) else { throw GoogleDriveFailure.changed }
            if let location = folder.current.browserLocation {
                guard let browser = browsers[location.browserID], browser.accountBinding == connection.binding,
                      browser.pending == nil else { throw GoogleDriveFailure.changed }
            }
            return .init(item: item, folder: folder)
        }
        guard let item = connection.items.first(where: { $0.id == id }) else { throw GoogleDriveFailure.unsupportedItem }
        return .init(item: item, folder: nil)
    }

    func checkReadSelection(_ target: FileReadSelection, generation current: UUID) throws {
        try checkFolderSelection(target.folder, generation: current)
        if let collection = target.collection, accountCollectionPage(for: collection.page) == nil {
            throw GoogleDriveFailure.changed
        }
    }

    func observeReadItem(_ target: FileReadSelection, grant: Grant, for use: MetadataUse = .snapshot,
                                 generation current: UUID) async throws -> Metadata {
        try checkReadSelection(target, generation: current)
        let file = try await metadata(target.item.id, grant: grant, for: use, in: target.parent,
                                      observingCollection: target.collection)
        try checkReadSelection(target, generation: current)
        return file
    }

    func checkFolderSelection(_ folder: FolderListing?, generation current: UUID) throws {
        try check(generation: current)
        guard let folder else { return }
        guard listing(for: folder.page) != nil else { throw GoogleDriveFailure.changed }
        if let location = folder.current.browserLocation, browsers[location.browserID]?.pending != nil {
            throw GoogleDriveFailure.changed
        }
    }

    /// A direct parent alone cannot prove that the displayed route is still
    /// inside the explicitly shared folder. Check every admitted edge.
    @discardableResult
    func validateBrowserRoute(_ folder: FolderListing?, connection: Connection,
                                      generation current: UUID) async throws -> Metadata? {
        try checkFolderSelection(folder, generation: current)
        guard let folder, let location = folder.current.browserLocation,
              let browser = browsers[location.browserID] else { return nil }
        let trail = folder.ancestors + [folder.current]
        let observed = try await browserAncestors(trail, selectedParent: browser.selectedParent,
            connection: connection, generation: current) {
            try self.checkFolderSelection(folder, generation: current)
        }
        try checkFolderSelection(folder, generation: current)
        guard observed.components == trail else { throw GoogleDriveFailure.changed }
        return observed.finalFolder
    }

    func directParent(of folder: FolderListing?) -> String? {
        if let parent = folder?.ancestors.last { return parent.id }
        if let location = folder?.current.browserLocation { return browsers[location.browserID]?.selectedParent }
        return nil
    }

    public func selectCopyDestination(_ picker: GoogleDriveDesktopPicker,
                                      callback: GoogleDriveDesktopPicker.Callback,
                                      clientSecret: GoogleDriveDesktopPicker.ClientSecret? = nil,
                                      verificationOnly: Bool = false) async throws -> GoogleDriveCopyDestination {
        guard picker.selection == .folder, pending == nil else { throw GoogleDriveFailure.serviceUnavailable }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let admitted = try await authorize(picker, callback: callback, clientSecret: clientSecret, generation: current)
        let observed = try await metadata(callback.fileID, grant: admitted.grant, for: .copyFolder)
        try check(generation: current)
        guard observed.isFolder, observed.driveId == nil, let version = observed.version, !version.isEmpty,
              verificationOnly || observed.canCreateDraft else { throw GoogleDriveFailure.unsupportedItem }
        connection = admitted
        return .init(name: observed.name, fileID: observed.id, version: version,
                     accountBinding: admitted.binding, session: current, allowsPublication: !verificationOnly)
    }

    public func publishNewTextCopy(_ contents: TextDocumentValue, named name: String,
                                   in destination: GoogleDriveCopyDestination,
                                   history: GoogleDriveCopyHistory,
                                   confirming: (@MainActor @Sendable () -> Bool)? = nil) async throws -> GoogleDriveCopyOutcome {
        try await publishNewItem(.text(contents.encoded, confirming: confirming), named: name, in: destination, history: history)
    }

    /// Keep the exact route across a draft or a group of publications. A
    /// new provider write still needs fresh admission to this same folder.
    public func capturePublicationFolder(in page: GoogleDriveFolderPage) -> GoogleDrivePublicationFolder? {
        guard pending == nil, let connection, let shown = listing(for: page), shown.destination != nil,
              let location = shown.current.browserLocation, let browser = browsers[location.browserID],
              browser.accountBinding == connection.binding, browser.pending == nil else { return nil }
        return .init(location: location, trail: shown.ancestors + [shown.current],
            accountBinding: connection.binding, session: generation)
    }

    public func observePublicationDestination(_ folder: GoogleDrivePublicationFolder) async throws -> GoogleDriveCopyDestination {
        guard pending == nil, let captured = connection, folder.session == generation,
              folder.accountBinding == captured.binding, browsers[folder.location.browserID] != nil else {
            throw GoogleDriveFailure.changed
        }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        let observed = try await validatePublicationFolder(folder, connection: connection, generation: current)
        guard observed.canCreateDraft, let version = observed.version, !version.isEmpty else { throw GoogleDriveFailure.changed }
        return .init(name: observed.name, fileID: observed.id, version: version, accountBinding: connection.binding,
            session: current, allowsPublication: true, boundFolder: folder)
    }

    func validatePublicationFolder(_ folder: GoogleDrivePublicationFolder, connection: Connection,
                                     generation current: UUID) async throws -> Metadata {
        let opened = try registeredPublicationBrowser(for: folder, connection: connection, generation: current)
        func requireRoute() throws {
            let browser = try registeredPublicationBrowser(for: folder, connection: connection, generation: current)
            guard browser.selectedParent == opened.selectedParent else { throw GoogleDriveFailure.changed }
        }
        let result = try await browserAncestors(folder.trail, selectedParent: opened.selectedParent,
            connection: connection, generation: current, checkRoute: requireRoute)
        try requireRoute()
        guard let selected = result.finalFolder, result.components == folder.trail,
              zip(result.components, folder.trail).allSatisfy({ live, captured in live.name.utf8.elementsEqual(captured.name.utf8) }) else {
            throw GoogleDriveFailure.changed
        }
        return selected
    }

    func registeredPublicationBrowser(for folder: GoogleDrivePublicationFolder, connection: Connection,
                                             generation current: UUID) throws -> BrowserFolders {
        try check(generation: current)
        let location = folder.location
        guard folder.session == current, folder.accountBinding == connection.binding,
              let browser = browsers[location.browserID], browser.accountBinding == connection.binding,
              browser.pending == nil, let path = browser.paths[location.id], path.id == folder.trail.last?.id,
              path.ancestors.map(\.id) == folder.trail.dropLast().map(\.id) else { throw GoogleDriveFailure.changed }
        return browser
    }

    public func publishNewTextCopy(_ contents: TextDocumentValue, named name: String, in page: GoogleDriveFolderPage,
                                   history: GoogleDriveCopyHistory,
                                   confirming: (@MainActor @Sendable () -> Bool)? = nil) async throws -> GoogleDriveCopyOutcome {
        let item = NewItem.text(contents.encoded, confirming: confirming)
        if page.isSharedDriveBrowser { return try await createSharedDriveItem(item, named: name, in: page, history: history) }
        return try await publishNewItem(item, named: name, on: page, history: history)
    }

    public func createFolder(named name: String, in page: GoogleDriveFolderPage,
                             history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        if page.isSharedDriveBrowser { return try await createSharedDriveItem(.folder, named: name, in: page, history: history) }
        return try await publishNewItem(.folder, named: name, on: page, history: history)
    }

    func createSharedDriveItem(_ item: NewItem, named name: String, in page: GoogleDriveFolderPage,
                                       history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        guard GoogleDriveCopyHistory.validName(name) else { throw GoogleDriveFailure.invalidCopyName }
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read); if pending == read.attempt { pending = nil } }
        pending = read.attempt
        let live = try await prepareConnection(read.connection, generation: read.generation)
        return try await createSharedDriveItem(item, named: name, in: .init(read: read), live: live, history: history)
    }

    func createSharedDriveItem(_ item: NewItem, named name: String, in folder: SharedDrivePublicationFolder,
                                       live: Connection, history: GoogleDriveCopyHistory,
                                       expectingFolderVersions: [String]? = nil,
                                       recordVerified: ((GoogleDriveCopyIntent, SharedDrivePublicationVerification) -> Void)? = nil)
        async throws -> GoogleDriveCopyOutcome {
        guard GoogleDriveCopyHistory.validName(name) else { throw GoogleDriveFailure.invalidCopyName }
        let read = folder.read
        let admitsFile = read.shown.page.canUploadFileToSharedDrive
        switch item {
        case .folder, .folderSource:
            guard folder.created == nil, read.shown.page.canCreateSharedDriveFolder else { throw GoogleDriveFailure.unsupportedItem }
        case .text(let bytes, _):
            guard folder.created == nil, admitsFile, bytes.count <= Self.maximumTextBytes else { throw GoogleDriveFailure.unsupportedItem }
        case .localFile(let selected, _, _):
            guard folder.created == nil, admitsFile,
                  selected.byteCount <= GoogleDriveLocalUpload.maximumBytes else { throw GoogleDriveFailure.unsupportedItem }
        case .folderChild(let selected, _, _, _):
            guard folder.created != nil, admitsFile,
                  selected.byteCount <= GoogleDriveLocalUpload.maximumBytes else { throw GoogleDriveFailure.unsupportedItem }
        case .driveFile, .checkedFolder, .checkedFileCopy: throw GoogleDriveFailure.unsupportedItem
        }
        func inspectTarget() async throws -> SharedDriveObservation {
            let current = try await inspectSharedPublicationFolder(folder, grant: live.grant)
            guard current.canAddChildren, item.kind == .folder || current.canDownload else { throw GoogleDriveFailure.authorizationRefused }
            return current
        }
        let before = try await inspectTarget()
        if let expectingFolderVersions, before.folderVersions != expectingFolderVersions { throw GoogleDriveFailure.changed }
        try await requireVacantSharedDriveName(name, in: read, grant: live.grant, folderID: folder.id)
        let data: Data?
        switch item {
        case .text(let bytes, _): data = bytes
        case .localFile(let selected, let fileSystem, let lifetime),
             .folderChild(let selected, _, let fileSystem, let lifetime):
            data = try await fileSystem.readGoogleDriveUpload(selected, retaining: lifetime)
        default: data = nil
        }
        try requireSharedDriveRead(read)
        let fileID = try await allocateFileID(grant: live.grant)
        try requireSharedDriveRead(read)
        guard !folder.trail.contains(where: { $0.id == fileID }) else { throw GoogleDriveFailure.changed }
        let bytes = data ?? Data()
        let intent = GoogleDriveCopyIntent(version: 2, id: UUID(), accountBinding: live.binding,
            folderID: folder.id, fileID: fileID, name: name, byteCount: bytes.count, digest: Data(SHA256.hash(data: bytes)),
            kind: item.kind, sharedDriveID: read.drive.id)
        let request = try Self.newItemRequest(intent, contents: data)
        return try await submitSharedDriveCreation(intent, in: folder, grant: live.grant, request: request,
                                                   history: history, recordVerified: recordVerified) {
            switch item {
            case .localFile(let selected, let fileSystem, let lifetime):
                try await fileSystem.validateGoogleDriveUpload(selected, retaining: lifetime)
            case .folderSource(let selection, let fileSystem, let lifetime),
                 .folderChild(_, let selection, let fileSystem, let lifetime):
                try await fileSystem.validateGoogleDriveFolderUpload(selection, retaining: lifetime)
            default: break
            }
            try await requireVacantSharedDriveName(name, in: read, grant: live.grant, folderID: folder.id)
            let ready = try await inspectTarget()
            guard ready.folderVersions == before.folderVersions else { throw GoogleDriveFailure.changed }
            if let confirm = item.draftConfirmation, await !confirm() { throw GoogleDriveFailure.changed }
        }
    }

    func inspectSharedPublicationFolder(_ folder: SharedDrivePublicationFolder, grant: Grant) async throws -> SharedDriveObservation {
        try requireSharedDriveRead(folder.read)
        let observed = try await inspectSharedDrive(folder.trail, grant: grant) { try requireSharedDriveRead(folder.read) }
        if let created = folder.created {
            let exact = try await publicationMetadata(created, grant: grant)
            try requireSharedDriveRead(folder.read)
            guard exact.matches(created), let version = exact.sharedDriveVersion, observed.folderVersions.last == version else {
                throw GoogleDriveFailure.changed
            }
        }
        return observed
    }

    func submitSharedDriveCreation(_ intent: GoogleDriveCopyIntent, in folder: SharedDrivePublicationFolder, grant: Grant,
                                           request: URLRequest, history: GoogleDriveCopyHistory,
                                           recordVerified: ((GoogleDriveCopyIntent, SharedDrivePublicationVerification) -> Void)? = nil,
                                           revalidate: () async throws -> Void) async throws -> GoogleDriveCopyOutcome {
        let review = GoogleDriveCopyReview(intent: intent)
        let authorizedRequest = try authorized(request, grant: grant)
        let receipt = try await history.add(intent)
        do {
            try await revalidate()
            try requireSharedDriveRead(folder.read)
            guard grant.isCurrent else { throw GoogleDriveFailure.changed }
        } catch {
            do { try await history.retire(receipt) }
            catch { return .notCreatedWithPendingRecord(review) }
            throw error
        }
        // The reserved file ID and marker are the only authority for a
        // possibly acknowledged output. A failing response never resubmits.
        _ = try? await transport.send(authorizedRequest, limit: 32 << 10)
        let verified: SharedDrivePublicationVerification
        do { verified = try await verifySharedDriveCreation(intent, in: folder, grant: grant) }
        catch { return .needsReview(review) }
        recordVerified?(intent, verified)
        return await acknowledgeVerifiedCreation(receipt, history: history)
    }

    func requireVacantSharedDriveName(_ name: String, in read: SharedDriveRead, grant: Grant, folderID: String? = nil) async throws {
        try requireSharedDriveRead(read)
        let parent = folderID ?? read.folder.id
        let predicate = "name = '\(Self.escapedQueryText(name))'"
        let response = try await listChildren(of: parent, constraints: [predicate], fields: Self.sharedDriveFileFacts,
            token: nil, grant: grant, sharedDriveID: read.drive.id)
        try requireSharedDriveRead(read)
        guard let returned = response.files, response.incompleteSearch != true, response.nextPageToken == nil else {
            throw GoogleDriveFailure.changed
        }
        let matches = try Self.checkedChildren(response, of: parent, access: .account, sharedDrive: read.drive.id) {
            $0.name.utf8.elementsEqual(name.utf8)
        }
        guard matches.count == returned.count else { throw GoogleDriveFailure.changed }
        guard matches.isEmpty else { throw GoogleDriveFailure.copyNameTaken }
    }

    func verifySharedDriveCreation(_ intent: GoogleDriveCopyIntent, in folder: SharedDrivePublicationFolder, grant: Grant)
        async throws -> SharedDrivePublicationVerification {
        let read = folder.read
        try requireSharedDriveRead(read)
        try intent.validate()
        guard intent.sharedDriveID == read.drive.id, intent.folderID == folder.id,
              intent.accountBinding == read.connection.binding else { throw GoogleDriveFailure.changed }
        let before = try await inspectSharedPublicationFolder(folder, grant: grant)
        let version = try await verify(intent, grant: grant, generation: read.generation)
        let after = try await inspectSharedPublicationFolder(folder, grant: grant)
        guard before.folderVersions == after.folderVersions else { throw GoogleDriveFailure.changed }
        return .init(parentVersions: after.folderVersions, itemVersion: version)
    }

    public func createTextFile(named name: String, in page: GoogleDriveFolderPage,
                               history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        let item = NewItem.text(Data())
        if page.isSharedDriveBrowser { return try await createSharedDriveItem(item, named: name, in: page, history: history) }
        return try await publishNewItem(item, named: name, on: page, history: history)
    }

    public func uploadLocalFile(_ selection: GoogleDriveLocalUpload, named name: String, in page: GoogleDriveFolderPage,
                                history: GoogleDriveCopyHistory, using fileSystem: LocalFileSystem,
                                retaining lifetime: (any Sendable)?,
                                requiringVacantName: Bool = false,
                                activeCloudRoots: (@MainActor @Sendable () throws -> [URL])? = nil,
                                uploadedBytes: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> GoogleDriveCopyOutcome {
        let item = NewItem.localFile(selection, fileSystem, lifetime)
        if page.isSharedDriveBrowser {
            guard activeCloudRoots == nil else { throw GoogleDriveFailure.unsupportedItem }
            return try await createSharedDriveItem(item, named: name, in: page, history: history)
        }
        return try await publishNewItem(item, named: name, on: page, history: history,
            uploadedBytes: uploadedBytes, localUploadRoots: activeCloudRoots, requiringVacantName: requiringVacantName)
    }

    public func uploadLocalFilesToSharedDrive(_ files: [GoogleDriveLocalUpload], in page: GoogleDriveFolderPage,
                                              history: GoogleDriveCopyHistory, using fileSystem: LocalFileSystem,
                                              retaining lifetime: (any Sendable)?,
                                              beforeFile: (@Sendable (Int) async throws -> Void)? = nil)
        async throws -> GoogleDriveFilesUploadOutcome {
        let names = files.map(\.name)
        guard (2...GoogleDriveLocalUpload.maximumGroupCount).contains(files.count),
              Set(names).count == names.count, names.allSatisfy(GoogleDriveCopyHistory.validName),
              files.allSatisfy({ $0.byteCount <= GoogleDriveLocalUpload.maximumBytes }) else {
            throw GoogleDriveFailure.localUploadUnavailable
        }
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read); if pending == read.attempt { pending = nil } }
        guard read.shown.page.canUploadFileToSharedDrive else { throw GoogleDriveFailure.unsupportedItem }
        pending = read.attempt
        let live = try await prepareConnection(read.connection, generation: read.generation)
        let folder = SharedDrivePublicationFolder(read: read)
        for file in files {
            try await fileSystem.validateGoogleDriveUpload(file, retaining: lifetime)
            try requireSharedDriveRead(read)
        }
        let initial = try await inspectSharedPublicationFolder(folder, grant: live.grant)
        var versions = initial.folderVersions
        var outcomes: [GoogleDriveCopyOutcome] = []
        for (index, file) in files.enumerated() {
            do {
                try await beforeFile?(index)
                try requireSharedDriveRead(read)
                let result = try await createSharedDriveItem(.localFile(file, fileSystem, lifetime), named: file.name,
                    in: folder, live: live, history: history, expectingFolderVersions: versions,
                    recordVerified: { _, verified in versions = verified.parentVersions })
                outcomes.append(result)
                if case .created(_, _, false) = result { continue }
                break
            } catch {
                return .init(items: outcomes, interruption: error)
            }
        }
        return .init(items: outcomes, interruption: nil)
    }

    public func uploadLocalFile(_ selection: GoogleDriveLocalUpload, named name: String, in destination: GoogleDriveCopyDestination,
                                on page: GoogleDriveFolderPage, history: GoogleDriveCopyHistory, using fileSystem: LocalFileSystem,
                                retaining lifetime: (any Sendable)?) async throws -> GoogleDriveCopyOutcome {
        guard let folder = destination.boundFolder, let shown = listing(for: page), shown.destination != nil,
              shown.current.browserLocation == folder.location else { throw GoogleDriveFailure.changed }
        return try await publishNewItem(.localFile(selection, fileSystem, lifetime), named: name,
            in: destination, history: history, shown: shown)
    }

    public func uploadLocalFolder(_ selection: GoogleDriveLocalFolderUpload, named name: String, in page: GoogleDriveFolderPage,
                                  history: GoogleDriveCopyHistory, using fileSystem: LocalFileSystem,
                                  retaining lifetime: (any Sendable)?, requiringVacantName: Bool = false,
                                  activeCloudRoots: (@MainActor @Sendable () throws -> [URL])? = nil,
                                  filesVerified: (@Sendable (Int, Int) async -> Void)? = nil)
        async throws -> GoogleDriveFolderUploadOutcome {
        if page.isSharedDriveBrowser {
            guard selection.depth == 0 else { throw GoogleDriveFailure.localFolderUploadUnavailable }
            return try await uploadLocalFolderToSharedDrive(selection, named: name, in: page, history: history,
                using: fileSystem, retaining: lifetime, filesVerified: filesVerified)
        }
        guard page.canOpenChild, let shown = listing(for: page), let containing = capturePublicationFolder(in: page) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        guard selection.depth == 0 || shown.page.showsAccountDrive && containing.trail.count + 1 + selection.depth <= Self.maximumFolderDepth
        else { throw GoogleDriveFailure.localFolderUploadUnavailable }
        let current = generation
        try await fileSystem.validateGoogleDriveFolderUpload(selection, retaining: lifetime, excluding: try await activeCloudRoots?() ?? [])
        let target = try await observePublicationDestination(containing)
        try checkFolderSelection(shown, generation: current)
        var intent: GoogleDriveCopyIntent?
        let folder = try await publishNewItem(.folderSource(selection, fileSystem, lifetime), named: name, in: target,
            history: history, shown: shown, localUploadRoots: activeCloudRoots,
            requiringVacantName: requiringVacantName, recordVerified: { intent = $0 })
        func childDestination(_ intents: [GoogleDriveCopyIntent]) async throws -> GoogleDriveCopyDestination {
            try checkFolderSelection(shown, generation: current)
            let uploaded = GoogleDriveUploadedFolder(publications: intents, parent: containing)
            return try await observeUploadedFolderDestination(uploaded, shown: shown, generation: current)
        }
        if !selection.subfolders.isEmpty {
            return await finishNestedFolderUpload(folder, intent: intent, source: selection, filesVerified: filesVerified,
                in: shown, to: childDestination, history: history, using: fileSystem, retaining: lifetime,
                requiringVacantName: requiringVacantName, activeCloudRoots: activeCloudRoots)
        }
        return await finishFolderUpload(folder, intent: intent, files: selection.files, witness: (), filesVerified: filesVerified,
            publishChild: { _, file, intent, _ in
                let child = try await childDestination([intent])
                let outcome = try await publishNewItem(.folderChild(file, selection, fileSystem, lifetime), named: file.name,
                    in: child, history: history, shown: shown, localUploadRoots: activeCloudRoots, requiringVacantName: requiringVacantName)
                return (outcome, ())
            }, checkCreatedFolder: { _, intent, _ in _ = try await childDestination([intent]) })
    }

    public func copyFolderFromNextcloud(_ source: NextcloudFolderCopySource, named name: String, in page: GoogleDriveFolderPage,
        history: GoogleDriveCopyHistory, confirming isCurrent: @escaping @MainActor @Sendable () -> Bool,
        filesVerified: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> GoogleDriveFolderUploadOutcome {
        guard page.canReceiveConnectedCopy, source.destinationPage == page.id, source.maximumSubfolderDepth == 0,
              let shown = listing(for: page), let containing = capturePublicationFolder(in: page) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let copy = CheckedCopy(deadline: .now + .seconds(90), isCurrent: isCurrent) { index, deadline in
            if let index { return try await source.readFile(at: index, before: deadline, confirming: isCurrent) }
            try await source.validate(before: deadline, confirming: isCurrent)
            return nil
        }
        return try await copyCheckedFolder(copy, files: source.files.map(\.name), named: name, in: shown,
            to: containing, history: history, filesVerified: filesVerified)
    }

    public func copyFromOneDrive(_ source: OneDriveGoogleDriveCopy, named name: String, in page: GoogleDriveFolderPage,
        into child: GoogleDriveSelectedItem? = nil,
        history: GoogleDriveCopyHistory, confirming isCurrent: @escaping @MainActor @Sendable () -> Bool,
        filesVerified: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> GoogleDriveConnectedCopyOutcome {
        guard page.canReceiveConnectedCopy, source.destinationPage == page.id, source.destinationItem == child?.id,
              GoogleDriveCopyHistory.validName(name),
              let shown = listing(for: page), let containing = capturePublicationFolder(in: page) else {
            throw GoogleDriveFailure.changed
        }
        let copy = CheckedCopy(deadline: .now + .seconds(90), isCurrent: isCurrent) { index, deadline in
            try await source.check(index, deadline, isCurrent)
        }
        if source.isFolder {
            guard child == nil, page.canReceiveConnectedFolderCopy(withSubfolders: source.containsSubfolders) else {
                throw GoogleDriveFailure.changed
            }
            return .folder(try await copyCheckedFolder(copy, files: source.files.map(\.name), named: name, in: shown,
                to: containing, history: history, filesVerified: filesVerified,
                subfolders: source.subfolders.map { ($0.name, $0.files.map(\.source)) }))
        }
        let active = generation
        try await copy.requireCurrent()
        if let child {
            guard page.allowsConnectedDropIntoFolder(child), let chosen = shown.page.items.first(where: { $0.id == child.id }),
                  let version = chosen.folderDownloadVersion else { throw GoogleDriveFailure.changed }
            let opened = try await openChildInSeparateBrowser(id: chosen.id, from: page)
            guard let location = opened.browserPath.last else { throw GoogleDriveFailure.changed }
            defer { closeBrowser(location.browserID) }
            try await copy.requireCurrent()
            try checkFolderSelection(shown, generation: active)
            guard opened.canReceiveConnectedCopy, let childListing = listing(for: opened),
                  let folder = capturePublicationFolder(in: opened) else { throw GoogleDriveFailure.changed }
            let destination = try await observePublicationDestination(folder)
            guard destination.fileID == chosen.id, destination.name.utf8.elementsEqual(chosen.name.utf8),
                  destination.version == version else { throw GoogleDriveFailure.changed }
            try checkFolderSelection(shown, generation: active)
            return .file(try await publishNewItem(.checkedFileCopy(copy, 0), named: name, in: destination,
                history: history, shown: childListing))
        }
        let destination = try await observePublicationDestination(containing)
        try checkFolderSelection(shown, generation: active)
        return .file(try await publishNewItem(.checkedFileCopy(copy, 0), named: name, in: destination,
            history: history, shown: shown))
    }

    public func duplicateFolder(_ review: GoogleDriveFolderCopyReview, named name: String, in page: GoogleDriveFolderPage,
        history: GoogleDriveCopyHistory, confirming isCurrent: @escaping @MainActor @Sendable () -> Bool,
        filesVerified: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> GoogleDriveFolderUploadOutcome {
        guard page.items.contains(where: { $0.id == review.original.itemID && page.allowsFolderDuplicate($0) })
        else { throw GoogleDriveFailure.changed }
        return try await copyPrivateFolder(review, named: name, from: page, to: page, history: history,
            confirming: isCurrent, filesVerified: filesVerified)
    }

    public func copyFolderToOtherBrowser(_ review: GoogleDriveFolderCopyReview, named name: String,
        from page: GoogleDriveFolderPage, to otherPage: GoogleDriveFolderPage, history: GoogleDriveCopyHistory,
        confirming isCurrent: @escaping @MainActor @Sendable () -> Bool,
        filesVerified: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> GoogleDriveFolderUploadOutcome {
        guard page.items.contains(where: { $0.id == review.original.itemID && otherPage.allowsReceivingMyDriveFolderCopy($0, from: page) })
        else { throw GoogleDriveFailure.changed }
        return try await copyPrivateFolder(review, named: name, from: page, to: otherPage, history: history,
            confirming: isCurrent, filesVerified: filesVerified)
    }

    public func copyFolderToOtherAccount(_ review: GoogleDriveFolderCopyReview, named name: String,
        from page: GoogleDriveFolderPage, to otherPage: GoogleDriveFolderPage, using receiver: GoogleDriveSession,
        history: GoogleDriveCopyHistory, confirming isCurrent: @escaping @MainActor @Sendable () -> Bool,
        filesVerified: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> GoogleDriveFolderUploadOutcome {
        let original = review.original
        guard receiver !== self, let source = connection, source.grant.access == .account,
              original.pageID == page.id, review.destinationPage == otherPage.id, original.generation == generation,
              listing(for: page) != nil, page.items.contains(where: {
                  $0.id == original.itemID && otherPage.allowsReceivingFolderCopyAcrossAccounts($0, from: page)
              }) else { throw GoogleDriveFailure.changed }
        let reader = privateFolderReader(original, in: page, confirming: isCurrent)
        return try await receiver.receiveFolderAcrossAccounts(reader, account: source.account,
            files: original.snapshot.files.map(\.revision.name), named: name, in: otherPage,
            history: history, filesVerified: filesVerified)
    }

    func receiveFolderAcrossAccounts(_ copy: CheckedCopy, account sourceAccount: String, files: [String],
        named name: String, in page: GoogleDriveFolderPage, history: GoogleDriveCopyHistory,
        filesVerified: (@Sendable (Int, Int) async -> Void)?) async throws -> GoogleDriveFolderUploadOutcome {
        try requireDifferentCopyAccount(sourceAccount, in: page)
        guard page.canReceiveConnectedFolderCopy(withSubfolders: false), let shown = listing(for: page),
              let containing = capturePublicationFolder(in: page) else { throw GoogleDriveFailure.changed }
        return try await copyCheckedFolder(copy, files: files, named: name, in: shown,
            to: containing, history: history, filesVerified: filesVerified)
    }

    func copyPrivateFolder(_ review: GoogleDriveFolderCopyReview, named name: String,
        from page: GoogleDriveFolderPage, to receiver: GoogleDriveFolderPage, history: GoogleDriveCopyHistory,
        confirming isCurrent: @escaping @MainActor @Sendable () -> Bool,
        filesVerified: (@Sendable (Int, Int) async -> Void)?) async throws -> GoogleDriveFolderUploadOutcome {
        let original = review.original
        guard original.pageID == page.id, review.destinationPage == receiver.id, original.generation == generation,
              let shown = listing(for: receiver), let containing = capturePublicationFolder(in: receiver),
              !containing.trail.contains(where: { $0.id == original.itemID }) else { throw GoogleDriveFailure.changed }
        guard GoogleDriveCopyHistory.validName(name), !review.requiresDifferentName || !original.name.utf8.elementsEqual(name.utf8) else {
            throw GoogleDriveFailure.invalidCopyName
        }
        let copy = privateFolderReader(original, in: page, confirming: isCurrent)
        return try await copyCheckedFolder(copy, files: original.snapshot.files.map(\.revision.name), named: name,
            in: shown, to: containing, history: history, filesVerified: filesVerified)
    }

    func privateFolderReader(_ original: GoogleDriveFolderDownload, in page: GoogleDriveFolderPage,
        confirming isCurrent: @escaping @MainActor @Sendable () -> Bool) -> CheckedCopy {
        let identifiers = Set(original.snapshot.files.map(\.id) + [original.itemID])
        return CheckedCopy(deadline: .now + .seconds(90), isCurrent: isCurrent, sourceIDs: identifiers) { [self] index, deadline in
            try await checkPrivateFolderSource(original.snapshot, id: original.itemID, in: page,
                generation: original.generation, member: index, deadline: deadline,
                requiringCopyCapability: true, confirming: isCurrent)
        }
    }

    func copyCheckedFolder(_ copy: CheckedCopy, files: [String], named name: String, in shown: FolderListing,
        to containing: GoogleDrivePublicationFolder, history: GoogleDriveCopyHistory,
        filesVerified: (@Sendable (Int, Int) async -> Void)?,
        subfolders: [(name: String, members: [Int])] = []) async throws -> GoogleDriveFolderUploadOutcome {
        let current = generation
        try checkFolderSelection(shown, generation: current)
        try await copy.requireCurrent()
        let target = try await observePublicationDestination(containing)
        try checkFolderSelection(shown, generation: current)
        var intent: GoogleDriveCopyIntent?
        let folder = try await publishNewItem(.checkedFolder(copy), named: name, in: target, history: history,
            shown: shown, recordVerified: { intent = $0 })
        func destination(_ trail: [GoogleDriveCopyIntent]) async throws -> GoogleDriveCopyDestination {
            try await copy.requireCurrent()
            return try await observeUploadedFolderDestination(.init(publications: trail, parent: containing),
                shown: shown, generation: current)
        }
        func upload(_ members: [Int], in group: GoogleDriveCopyOutcome, intent: GoogleDriveCopyIntent?,
                    below parents: [GoogleDriveCopyIntent], reporting offset: Int) async -> GoogleDriveFolderUploadOutcome {
            await finishFolderUpload(group, intent: intent, files: members, witness: (),
                filesVerified: { count, _ in await filesVerified?(offset + count, files.count) },
                publishChild: { _, index, intent, _ in
                    let child = try await destination(parents + [intent])
                    let outcome = try await publishNewItem(.checkedFileCopy(copy, index), named: files[index],
                        in: child, history: history, shown: shown)
                    return (outcome, ())
                }, checkCreatedFolder: { _, intent, _ in
                    _ = try await destination(parents + [intent])
                    try await copy.validate()
                })
        }
        guard !subfolders.isEmpty else { return await upload(Array(files.indices), in: folder, intent: intent, below: [], reporting: 0) }
        var completed = 0, foldersCompleted = 0
        func result(_ interruption: GoogleDriveFolderUploadOutcome.Interruption? = nil) -> GoogleDriveFolderUploadOutcome {
            .init(folder: folder, filesVerified: completed, totalFiles: files.count, interruption: interruption,
                subfoldersVerified: foldersCompleted, totalSubfolders: subfolders.count)
        }
        guard case .created(_, _, false) = folder, let intent else { return result() }
        let nested = Set(subfolders.flatMap(\.members))
        let direct = await upload(files.indices.filter { !nested.contains($0) }, in: folder, intent: intent, below: [], reporting: 0)
        completed = direct.filesVerified
        if let interruption = direct.interruption { return result(interruption) }
        do {
            for child in subfolders {
                let parent = try await destination([intent])
                var childIntent: GoogleDriveCopyIntent?
                let outcome = try await publishNewItem(.checkedFolder(copy), named: child.name, in: parent,
                    history: history, shown: shown, recordVerified: { childIntent = $0 })
                guard case .created(_, _, let pending) = outcome, let childIntent else { return result(.checkChildActivity) }
                foldersCompleted += 1
                guard !pending else { return result(.checkChildActivity) }
                let content = await upload(child.members, in: outcome, intent: childIntent, below: [intent], reporting: completed)
                completed += content.filesVerified
                if let interruption = content.interruption { return result(interruption) }
                if child.members.isEmpty { _ = try await destination([intent, childIntent]) }
            }
            try await copy.validate()
            _ = try await destination([intent])
            return result()
        } catch {
            return result(Task.isCancelled || error is CancellationError ? .stopped : .sourceOrFolderChanged)
        }
    }

    func uploadLocalFolderToSharedDrive(_ selection: GoogleDriveLocalFolderUpload, named name: String, in page: GoogleDriveFolderPage,
                                               history: GoogleDriveCopyHistory, using fileSystem: LocalFileSystem,
                                               retaining lifetime: (any Sendable)?, filesVerified: (@Sendable (Int, Int) async -> Void)?)
        async throws -> GoogleDriveFolderUploadOutcome {
        guard GoogleDriveCopyHistory.validName(name) else { throw GoogleDriveFailure.invalidCopyName }
        let read = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(read); if pending == read.attempt { pending = nil } }
        let shown = read.shown.page
        guard shown.canOpenChild, shown.canCreateSharedDriveFolder, shown.canUploadFileToSharedDrive else {
            throw GoogleDriveFailure.unsupportedItem
        }
        pending = read.attempt
        let live = try await prepareConnection(read.connection, generation: read.generation)
        try await fileSystem.validateGoogleDriveFolderUpload(selection, retaining: lifetime)
        try requireSharedDriveRead(read)
        var intent: GoogleDriveCopyIntent?
        var expectedFolderVersions: [String] = []
        let folder = try await createSharedDriveItem(.folderSource(selection, fileSystem, lifetime), named: name,
            in: .init(read: read), live: live, history: history, recordVerified: { verifiedIntent, verified in
                intent = verifiedIntent
                expectedFolderVersions = verified.parentVersions + [verified.itemVersion]
            })
        return await finishFolderUpload(folder, intent: intent, files: selection.files,
            witness: expectedFolderVersions, filesVerified: filesVerified,
            publishChild: { session, file, intent, versions in
                try await session.publishSharedDriveFolderChild(.folderChild(file, selection, fileSystem, lifetime), named: file.name,
                    in: .init(read: read, created: intent), live: live, history: history, expectingFolderVersions: versions)
            }, checkCreatedFolder: { session, intent, versions in
                let current = try await session.inspectSharedPublicationFolder(.init(read: read, created: intent), grant: live.grant)
                guard current.folderVersions == versions else { throw GoogleDriveFailure.changed }
            })
    }

    func publishSharedDriveFolderChild(_ item: NewItem, named name: String, in folder: SharedDrivePublicationFolder,
        live: Connection, history: GoogleDriveCopyHistory, expectingFolderVersions versions: [String]) async throws
        -> (GoogleDriveCopyOutcome, [String]) {
        var nextVersions = versions
        let outcome = try await createSharedDriveItem(item, named: name, in: folder, live: live, history: history,
            expectingFolderVersions: versions, recordVerified: { _, verified in nextVersions = verified.parentVersions })
        return (outcome, nextVersions)
    }

    func finishFolderUpload<File: Sendable, Witness: Sendable>(_ folder: GoogleDriveCopyOutcome,
        intent: GoogleDriveCopyIntent?, files: [File], witness initialWitness: Witness,
        filesVerified: (@Sendable (Int, Int) async -> Void)?,
        publishChild: (isolated GoogleDriveSession, File, GoogleDriveCopyIntent, Witness) async throws -> (GoogleDriveCopyOutcome, Witness),
        checkCreatedFolder: (isolated GoogleDriveSession, GoogleDriveCopyIntent, Witness) async throws -> Void)
        async -> GoogleDriveFolderUploadOutcome {
        let total = files.count
        var completed = 0
        var witness = initialWitness
        func result(_ interruption: GoogleDriveFolderUploadOutcome.Interruption? = nil) -> GoogleDriveFolderUploadOutcome {
            .init(folder: folder, filesVerified: completed, totalFiles: total, interruption: interruption)
        }
        // A publication needing review stops this group before any body can
        // be sent to a newly created folder.
        guard case .created(_, _, false) = folder, let intent else { return result() }
        if total > 0 { await filesVerified?(0, total) }
        for file in files {
            do {
                let (outcome, nextWitness) = try await publishChild(self, file, intent, witness)
                witness = nextWitness
                switch outcome {
                case .created(_, _, let privatePending):
                    completed += 1
                    await filesVerified?(completed, total)
                    if privatePending { return result(.checkChildActivity) }
                case .needsReview, .notCreatedWithPendingRecord: return result(.checkChildActivity)
                }
            } catch {
                return result(Task.isCancelled || error is CancellationError ? .stopped : .sourceOrFolderChanged)
            }
        }
        if total > 0 {
            do {
                try await checkCreatedFolder(self, intent, witness)
            } catch {
                return result(Task.isCancelled || error is CancellationError ? .stopped : .sourceOrFolderChanged)
            }
        }
        return result()
    }

    func finishNestedFolderUpload(_ root: GoogleDriveCopyOutcome, intent: GoogleDriveCopyIntent?,
        source: GoogleDriveLocalFolderUpload, filesVerified: (@Sendable (Int, Int) async -> Void)?, in shown: FolderListing,
        to destination: ([GoogleDriveCopyIntent]) async throws -> GoogleDriveCopyDestination, history: GoogleDriveCopyHistory,
        using fileSystem: LocalFileSystem, retaining lifetime: (any Sendable)?, requiringVacantName: Bool,
        activeCloudRoots: (@MainActor @Sendable () throws -> [URL])?) async -> GoogleDriveFolderUploadOutcome {
        let total = source.fileNames.count, subfolderTotal = source.subfolderNames.count
        var completed = 0, subfoldersCompleted = 0
        func result(_ interruption: GoogleDriveFolderUploadOutcome.Interruption?) -> GoogleDriveFolderUploadOutcome {
            .init(folder: root, filesVerified: completed, totalFiles: total, interruption: interruption,
                subfoldersVerified: subfoldersCompleted, totalSubfolders: subfolderTotal)
        }
        guard case .created(_, _, false) = root, let intent else { return result(nil) }

        func populate(_ current: GoogleDriveLocalFolderUpload, in trail: [GoogleDriveCopyIntent],
                      isolation: isolated GoogleDriveSession) async throws
            -> GoogleDriveFolderUploadOutcome.Interruption? {
            for file in current.files {
                let target = try await destination(trail)
                let outcome = try await publishNewItem(.folderChild(file, source, fileSystem, lifetime), named: file.name,
                    in: target, history: history, shown: shown, localUploadRoots: activeCloudRoots, requiringVacantName: requiringVacantName)
                guard case .created(_, _, let pending) = outcome else { return .checkChildActivity }
                completed += 1
                await filesVerified?(completed, total)
                if pending { return .checkChildActivity }
            }
            for subfolder in current.subfolders {
                let target = try await destination(trail)
                var receipt: GoogleDriveCopyIntent?
                let outcome = try await publishNewItem(.folderSource(source, fileSystem, lifetime), named: subfolder.name,
                    in: target, history: history, shown: shown, localUploadRoots: activeCloudRoots,
                    requiringVacantName: requiringVacantName, recordVerified: { receipt = $0 })
                guard case .created(_, _, let pending) = outcome, let receipt else { return .checkChildActivity }
                subfoldersCompleted += 1
                if pending { return .checkChildActivity }
                if let interrupted = try await populate(subfolder, in: trail + [receipt], isolation: isolation) { return interrupted }
            }
            _ = try await destination(trail)
            return nil
        }

        if total > 0 { await filesVerified?(0, total) }
        do {
            let interruption = try await populate(source, in: [intent], isolation: self)
            return result(interruption)
        } catch {
            return result(Task.isCancelled || error is CancellationError ? .stopped : .sourceOrFolderChanged)
        }
    }

    public func duplicateFile(id: String, named name: String, in page: GoogleDriveFolderPage,
                              history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        if page.isSharedDriveBrowser { return try await copySharedDriveFile(id: id, named: name, from: page, history: history) }
        guard let connection else { throw GoogleDriveFailure.unsupportedItem }
        let source = try itemForRead(id: id, in: page, connection: connection)
        guard source.item.canDuplicateFile, !source.item.name.utf8.elementsEqual(name.utf8) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        return try await publishNewItem(.driveFile(source), named: name, on: page, history: history)
    }

    func copySharedDriveFile(id: String, named name: String, from page: GoogleDriveFolderPage,
                                     to otherPage: GoogleDriveFolderPage? = nil, history: GoogleDriveCopyHistory,
                                     requireCurrentPanes: () async throws -> Void = {}) async throws -> GoogleDriveCopyOutcome {
        guard GoogleDriveCopyHistory.validName(name) else { throw GoogleDriveFailure.invalidCopyName }
        let source = try beginSharedDriveItemRead(id: id, in: page)
        let scope = source.scope
        defer { finishSharedDriveRead(scope) }
        guard scope.shown.page.namePrefix == nil, !scope.shown.page.starredOnly,
              source.selected.canDuplicateFile,
              let revision = source.selected.storedRevision(inSharedDrive: scope.drive.id),
              let data = source.selected.downloadableRevision, let digest = data.digest else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let target: SharedDriveRead
        if let otherPage {
            guard otherPage.allowsReceivingSharedDriveCopy(from: scope.shown.page) else {
                throw GoogleDriveFailure.unsupportedItem
            }
            target = try beginSharedDriveRead(in: otherPage)
        } else {
            target = scope
        }
        defer {
            if otherPage != nil { finishSharedDriveRead(target) }
            if pending == scope.attempt { pending = nil }
        }
        guard target.shown.page.canUploadFileToSharedDrive, target.drive.id == scope.drive.id,
              target.folder.id != scope.folder.id || !source.selected.name.utf8.elementsEqual(name.utf8) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        pending = scope.attempt
        let live = try await prepareConnection(scope.connection, generation: scope.generation)
        let destination = SharedDrivePublicationFolder(read: target)

        func requireBothPages() throws {
            try requireSharedDriveRead(scope)
            try requireSharedDriveRead(target)
            try Task.checkCancellation()
        }

        func checkSource() async throws -> SharedDriveObservation {
            let folder = try await inspectSharedDrive(scope.shown.route.trail, grant: live.grant, requireAttempt: requireBothPages)
            guard folder.canDownload else { throw GoogleDriveFailure.authorizationRefused }
            let selected = try await observeSharedDriveItem(source, grant: live.grant,
                fields: Self.sharedDriveFileFacts + ",headRevisionId,sha256Checksum,capabilities(canCopy,canDownload)")
            guard selected.canDuplicateFile, selected.storedRevision(inSharedDrive: scope.drive.id) == revision,
                  selected.downloadableRevision == data else { throw GoogleDriveFailure.changed }
            return folder
        }

        func checkDestination() async throws -> SharedDriveObservation {
            let folder = try await inspectSharedPublicationFolder(destination, grant: live.grant)
            guard folder.canAddChildren, folder.canDownload else { throw GoogleDriveFailure.authorizationRefused }
            return folder
        }

        try await requireCurrentPanes()
        try requireBothPages()
        let before = try await checkSource()
        let targetBefore = if scope.browserID != target.browserID { try await checkDestination() } else { before }
        guard targetBefore.canAddChildren else { throw GoogleDriveFailure.authorizationRefused }
        try await requireVacantSharedDriveName(name, in: target, grant: live.grant)
        let newID = try await allocateFileID(grant: live.grant)
        try requireBothPages()
        guard newID != id, !scope.shown.route.trail.contains(where: { $0.id == newID }),
              !destination.trail.contains(where: { $0.id == newID }) else { throw GoogleDriveFailure.changed }
        let intent = GoogleDriveCopyIntent(version: 2, id: scope.attempt, accountBinding: live.binding,
            folderID: target.folder.id, fileID: newID, name: name, byteCount: data.byteCount, digest: digest, kind: .file,
            sharedDriveID: scope.drive.id)
        var request = URLRequest(url: Self.driveURL("/drive/v3/files/" + id + "/copy", query: [
            .init(name: "supportsAllDrives", value: "true"), .init(name: "copyComments", value: "false"),
            .init(name: "ignoreDefaultVisibility", value: "true"), .init(name: "fields", value: "id")
        ]))
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["id": newID, "name": name,
            "parents": [target.folder.id], "appProperties": [Self.copyMarker: intent.id.uuidString]])
        return try await submitSharedDriveCreation(intent, in: destination, grant: live.grant, request: request, history: history) {
            try await requireVacantSharedDriveName(name, in: target, grant: live.grant)
            let current = try await checkSource()
            let receiving = if scope.browserID != target.browserID { try await checkDestination() } else { current }
            guard receiving.canAddChildren, current.folderVersions == before.folderVersions,
                  receiving.folderVersions == targetBefore.folderVersions else { throw GoogleDriveFailure.changed }
            try await requireCurrentPanes()
            try requireBothPages()
        }
    }

    /// Create a verified new file in a second checked browser. The original
    /// and receiving page each retain their own provider route and lifetime.
    public func copyFileToOtherBrowser(id: String, named name: String, from page: GoogleDriveFolderPage,
                                       to otherPage: GoogleDriveFolderPage, history: GoogleDriveCopyHistory,
                                       requireCurrentPanes: @escaping @Sendable () async throws -> Void) async throws -> GoogleDriveCopyOutcome {
        if page.isSharedDriveBrowser {
            return try await copySharedDriveFile(id: id, named: name, from: page, to: otherPage, history: history,
                                                 requireCurrentPanes: requireCurrentPanes)
        }
        guard let connection, let from = page.browserPath.last, let to = otherPage.browserPath.last,
              from.browserID != to.browserID, let target = listing(for: otherPage), target.destination != nil else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let source = try itemForRead(id: id, in: page, connection: connection)
        guard source.item.canDuplicateFile, let origin = source.folder?.current else { throw GoogleDriveFailure.unsupportedItem }
        if origin.id == target.current.id, source.item.name.utf8.elementsEqual(name.utf8) {
            throw GoogleDriveFailure.invalidCopyName
        }
        return try await publishNewItem(.driveFile(source, requireCurrentPanes: requireCurrentPanes),
            named: name, on: otherPage, history: history)
    }

    /// Copy one stored file across two account grants. Only the receiving
    /// session gets publication authority. The source supplies checked bytes.
    public func copyFileToOtherAccount(id: String, named name: String, from page: GoogleDriveFolderPage,
        to otherPage: GoogleDriveFolderPage, using receiver: GoogleDriveSession, history: GoogleDriveCopyHistory,
        confirming currentPanes: @escaping @MainActor @Sendable () -> Bool) async throws -> GoogleDriveCopyOutcome {
        guard receiver !== self, pending == nil, let captured = connection, captured.grant.access == .account,
              page.showsAccountDrive, !page.isSharedDriveBrowser, !page.isAccountCollection,
              page.namePrefix == nil, !page.starredOnly, otherPage.canReceiveConnectedCopy,
              otherPage.reconnectIdentity != page.reconnectIdentity else { throw GoogleDriveFailure.unsupportedItem }
        let source = try itemForRead(id: id, in: page, connection: captured)
        guard source.item.canDuplicateFile, source.folder?.current.browserLocation != nil else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let expected = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let copy = CheckedCopy(deadline: .now + .seconds(90), isCurrent: currentPanes, sourceIDs: [id]) { [self] index, deadline in
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, await currentPanes() else { throw GoogleDriveFailure.changed }
            return try await readAcrossAccounts(source, connection: captured, generation: expected, reading: index != nil)
        }
        try await copy.requireCurrent()
        return try await receiver.receiveAcrossAccounts(copy, account: captured.account, named: name, in: otherPage, history: history)
    }

    func readAcrossAccounts(_ source: FileReadSelection, connection captured: Connection, generation expected: UUID,
                                    reading: Bool) async throws -> Data? {
        let active = try await prepareConnection(captured, generation: expected)
        try await validateBrowserRoute(source.folder, connection: active, generation: expected)
        let checked = try await checkedDuplicateSource(source, grant: active.grant, generation: expected)
        guard reading else { return nil }
        let (body, fresh) = try await readBlob(checked, for: source, grant: active.grant, generation: expected,
            maximum: GoogleDriveLocalUpload.maximumBytes)
        guard fresh.canDuplicateFile else { throw GoogleDriveFailure.changed }
        try await validateBrowserRoute(source.folder, connection: active, generation: expected)
        return body
    }

    func receiveAcrossAccounts(_ copy: CheckedCopy, account sourceAccount: String, named name: String,
                                       in page: GoogleDriveFolderPage, history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        try requireDifferentCopyAccount(sourceAccount, in: page)
        return try await publishNewItem(.checkedFileCopy(copy, 0), named: name, on: page, history: history, requiringVacantName: true)
    }

    func requireDifferentCopyAccount(_ sourceAccount: String, in page: GoogleDriveFolderPage) throws {
        guard let connection, connection.grant.access == .account, connection.account != sourceAccount,
              page.reconnectIdentity?.binding == connection.binding, page.canReceiveConnectedCopy
        else { throw GoogleDriveFailure.accountChanged }
    }

    public func observeMove(id: String, from page: GoogleDriveFolderPage,
                            to otherPage: GoogleDriveFolderPage) async throws -> GoogleDriveMoveSelection {
        guard pending == nil, let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        let pair = try movePair(id: id, from: page, to: otherPage, connection: captured, generation: current)
        let intent = GoogleDriveMoveIntent(id: attempt, accountBinding: captured.binding, item: pair.item,
            sourceTrail: pair.source.map(\.id), destinationTrail: pair.destination.map(\.id))
        try intent.validate()
        offeredMove = nil
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        let baseline = try await observeMoveBaseline(intent, pair: pair, connection: live)
        _ = try movePair(id: id, from: page, to: otherPage, connection: live, generation: current)
        try Task.checkCancellation()
        let reviewed = GoogleDriveMoveIntent(id: attempt, accountBinding: captured.binding, item: pair.item,
            sourceTrail: intent.sourceTrail, destinationTrail: intent.destinationTrail, folderContents: baseline.contents)
        try reviewed.validate()
        offeredMove = attempt
        return .init(intent: reviewed, sourceVersion: baseline.source, destinationVersion: baseline.destination,
                     sourcePage: page.id, destinationPage: otherPage.id, session: current)
    }

    public func moveItemToOtherBrowser(_ selection: GoogleDriveMoveSelection, from page: GoogleDriveFolderPage,
                                       to otherPage: GoogleDriveFolderPage, history: GoogleDriveMoveHistory,
                                       requireCurrentPanes: @escaping @Sendable () async throws -> Void) async throws -> GoogleDriveMoveOutcome {
        let intent = selection.intent, current = selection.session
        guard pending == nil, let captured = connection, captured.binding == intent.accountBinding,
              offeredMove == intent.id, page.id == selection.sourcePage, otherPage.id == selection.destinationPage else {
            throw GoogleDriveFailure.changed
        }
        let pair = try movePair(id: intent.item.id, from: page, to: otherPage, connection: captured, generation: current)
        guard pair.item == intent.item, pair.source.map(\.id) == intent.sourceTrail, pair.destination.map(\.id) == intent.destinationTrail,
              let source = intent.sourceTrail.last, let destination = intent.destinationTrail.last else { throw GoogleDriveFailure.changed }
        offeredMove = nil
        pending = intent.id
        defer { if pending == intent.id { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        var request = URLRequest(url: Self.fileURL(intent.item.id, query: [
            .init(name: "addParents", value: destination), .init(name: "removeParents", value: source),
            .init(name: "fields", value: "id,parents,version")
        ]))
        request.httpMethod = "PATCH"
        let authorizedRequest = try authorized(request, grant: live.grant)
        try await requireCurrentPanes()
        _ = try movePair(id: intent.item.id, from: page, to: otherPage, connection: live, generation: current)
        let receipt = try await history.add(intent)
        do {
            let baseline = try await observeMoveBaseline(intent, pair: pair, connection: live)
            guard baseline.source == selection.sourceVersion, baseline.destination == selection.destinationVersion,
                  baseline.contents == intent.folderContents, live.grant.isCurrent else { throw GoogleDriveFailure.changed }
            try await requireCurrentPanes()
            _ = try movePair(id: intent.item.id, from: page, to: otherPage, connection: live, generation: current)
            try Task.checkCancellation()
        } catch {
            if await Self.moveRecordRemains(receipt, history: history) { return .notSubmittedWithPendingRecord }
            throw error
        }
        _ = try? await transport.send(authorizedRequest, limit: 4_096)
        do {
            try await requireCurrentPanes()
            _ = try movePair(id: intent.item.id, from: page, to: otherPage, connection: live, generation: current)
            return try await verifyRecordedMove(receipt, in: page, connection: live, generation: current, history: history,
                checkingFolderContents: intent.item.isFolder)
        } catch { return .needsReview }
    }

    public func verifyMove(_ review: GoogleDriveMoveReview, in page: GoogleDriveFolderPage,
                           history: GoogleDriveMoveHistory) async throws -> GoogleDriveMoveOutcome {
        guard pending == nil, let captured = connection, captured.binding == review.intent.accountBinding else {
            throw GoogleDriveFailure.accountChanged
        }
        let current = generation, attempt = UUID()
        try requireMoveReviewVisit(review.intent, in: page, connection: captured, generation: current)
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let receipt = try await history.reserveReview(review)
        let live = try await prepareConnection(captured, generation: current)
        return try await verifyRecordedMove(receipt, in: page, connection: live, generation: current, history: history)
    }

    func verifyRecordedMove(_ receipt: GoogleDriveMoveHistory.Reservation, in page: GoogleDriveFolderPage,
                                    connection: Connection, generation current: UUID, history: GoogleDriveMoveHistory,
                                    checkingFolderContents: Bool = false)
        async throws -> GoogleDriveMoveOutcome {
        let intent = receipt.intent
        try requireMoveReviewVisit(intent, in: page, connection: connection, generation: current)
        _ = try await observeMoveFolders(intent, connection: connection)
        let item = try await metadata(intent.item.id, grant: connection.grant, for: .paneMove)
        try await requirePrivateMoveItem(item, connection: connection)
        if checkingFolderContents || intent.folderContents != nil {
            let observed = try await observeMoveFolderContents(item, connection: connection)
            guard observed?.count == intent.folderContents?.count,
                  observed?.contentsDigest == intent.folderContents?.contentsDigest else { return .needsReview }
            if intent.folderContents != nil { _ = try await observeMoveFolders(intent, connection: connection) }
        }
        try requireMoveReviewVisit(intent, in: page, connection: connection, generation: current)
        try Task.checkCancellation()
        guard let revision = item.renameObservation(), revision.identifiesSameItem(as: intent.item),
              revision.name.utf8.elementsEqual(intent.item.name.utf8), revision.version >= intent.item.version,
              let source = intent.sourceTrail.last, let target = intent.destinationTrail.last else { return .needsReview }
        if item.isChild(of: source) { return .originalFolderVisible }
        guard item.isChild(of: target), revision.version > intent.item.version else { return .needsReview }
        return .destinationVisible(privateRecordPending: await Self.moveRecordRemains(receipt, history: history))
    }

    static func moveRecordRemains(_ receipt: GoogleDriveMoveHistory.Reservation, history: GoogleDriveMoveHistory) async -> Bool {
        let job = Task.detached(priority: .utility) { try await history.retire(receipt) }
        return (try? await job.value) == nil
    }

    struct MovePair {
        let item: GoogleDriveItemRevision
        let source: [FolderComponent]
        let destination: [FolderComponent]
    }

    func movePair(id: String, from page: GoogleDriveFolderPage, to otherPage: GoogleDriveFolderPage,
                          connection: Connection, generation current: UUID) throws -> MovePair {
        let source = try moveVisit(page, connection: connection, generation: current)
        let target = try moveVisit(otherPage, connection: connection, generation: current)
        guard source.current.id != target.current.id, source.current.browserLocation?.browserID != target.current.browserLocation?.browserID,
              source.destination != nil, target.destination != nil,
              let item = source.page.items.first(where: { $0.id == id })?.moveWitness else { throw GoogleDriveFailure.unsupportedItem }
        let origin = source.ancestors + [source.current], destination = target.ancestors + [target.current]
        guard !destination.contains(where: { $0.id == item.id }),
              !item.isFolder || !source.page.isIncomplete && !target.page.isIncomplete else { throw GoogleDriveFailure.unsupportedItem }
        return .init(item: item, source: origin, destination: destination)
    }

    func moveVisit(_ page: GoogleDriveFolderPage, connection: Connection, generation current: UUID) throws -> FolderListing {
        _ = try requireConnection(connection.binding, generation: current)
        guard page.showsAccountDrive, !page.isAccountCollection, !page.isSharedDriveBrowser,
              page.namePrefix == nil, !page.starredOnly else { throw GoogleDriveFailure.unsupportedItem }
        guard let shown = listing(for: page), let location = shown.current.browserLocation,
              let browser = browsers[location.browserID], browser.accountBinding == connection.binding, browser.selectedParent == nil else {
            throw GoogleDriveFailure.changed
        }
        try checkFolderSelection(shown, generation: current)
        return shown
    }

    func requireMoveReviewVisit(_ intent: GoogleDriveMoveIntent, in page: GoogleDriveFolderPage,
                                        connection: Connection, generation current: UUID) throws {
        guard intent.accountBinding == connection.binding else { throw GoogleDriveFailure.accountChanged }
        let shown = try moveVisit(page, connection: connection, generation: current)
        let trail = (shown.ancestors + [shown.current]).map(\.id)
        guard trail == intent.sourceTrail || trail == intent.destinationTrail else { throw GoogleDriveFailure.changed }
    }

    func observeMoveBaseline(_ intent: GoogleDriveMoveIntent, pair: MovePair, connection: Connection)
        async throws -> (source: String, destination: String, contents: GoogleDriveMoveIntent.FolderContents?) {
        let folders = try await observeMoveFolders(intent, connection: connection)
        guard let source = pair.source.last, let target = pair.destination.last,
              (pair.source + pair.destination).allSatisfy({ prior in
                  folders[prior.id]?.name.utf8.elementsEqual(prior.name.utf8) == true
              }), let origin = folders[source.id], let receiver = folders[target.id],
              let originalVersion = origin.sharedDriveVersion, let targetVersion = receiver.sharedDriveVersion,
              origin.capabilities?.canRemoveChildren == true, receiver.canCreateDraft else {
            throw GoogleDriveFailure.authorizationRefused
        }
        do { try await requireVacantOwnedItemName(intent.item.name, in: target.id, grant: connection.grant) }
        catch GoogleDriveFailure.copyNameTaken { throw GoogleDriveFailure.moveNameTaken }
        let item = try await metadata(intent.item.id, grant: connection.grant, for: .paneMove)
        guard item.isChild(of: source.id), item.moveObservation == intent.item,
              item.name.utf8.elementsEqual(intent.item.name.utf8) else { throw GoogleDriveFailure.changed }
        try await requirePrivateMoveItem(item, connection: connection)
        let contents = item.isFolder ? try await observeMoveFolderContents(item, connection: connection) : nil
        if contents != nil {
            let finalFolders = try await observeMoveFolders(intent, connection: connection)
            guard (pair.source + pair.destination).allSatisfy({ component in
                let folder = finalFolders[component.id]
                return folder?.name.utf8.elementsEqual(component.name.utf8) == true
                    && folder?.sharedDriveVersion == folders[component.id]?.sharedDriveVersion
            }), finalFolders[source.id]?.capabilities?.canRemoveChildren == true,
               finalFolders[target.id]?.canCreateDraft == true else { throw GoogleDriveFailure.changed }
            do { try await requireVacantOwnedItemName(intent.item.name, in: target.id, grant: connection.grant) }
            catch GoogleDriveFailure.copyNameTaken { throw GoogleDriveFailure.moveNameTaken }
        }
        return (originalVersion, targetVersion, contents)
    }

    func observeMoveFolderContents(_ folder: Metadata, connection: Connection)
        async throws -> GoogleDriveMoveIntent.FolderContents? {
        guard folder.isFolder, folder.capabilities?.canListChildren == true, let observed = folder.renameObservation() else {
            throw GoogleDriveFailure.moveFolderNotEmpty
        }
        let ids = try await moveFolderChildIDs(folder.id, connection: connection)
        var members: [GoogleDriveItemRevision] = []
        for start in stride(from: 0, to: ids.count, by: 4) {
            try Task.checkCancellation()
            let batch = ids[start..<min(start + 4, ids.count)]
            try await withThrowingTaskGroup(of: GoogleDriveItemRevision.self) { group in
                for id in batch {
                    group.addTask { try await self.checkedMoveFolderMember(id, in: folder.id, connection: connection) }
                }
                for try await member in group { members.append(member) }
            }
        }
        if !ids.isEmpty, try await moveFolderChildIDs(folder.id, connection: connection) != ids {
            throw GoogleDriveFailure.changed
        }
        let checked = try await metadata(folder.id, grant: connection.grant, for: .paneMove)
        guard checked.renameObservation() == observed, checked.parents == folder.parents,
              checked.name.utf8.elementsEqual(observed.name.utf8), checked.shared == false,
              checked.inheritedPermissionsDisabled == false, checked.capabilities?.canListChildren == true,
              checked.capabilities?.canMoveItemWithinDrive == folder.capabilities?.canMoveItemWithinDrive else {
            throw GoogleDriveFailure.changed
        }
        return members.isEmpty ? nil : try .init(members: members)
    }

    func moveFolderChildIDs(_ folder: String, connection: Connection) async throws -> [String] {
        struct Inventory: Decodable {
            struct Child: Decodable { let id: String }
            let files: [Child]
            let nextPageToken: String?
            let incompleteSearch: Bool?
        }
        let limit = GoogleDriveMoveIntent.FolderContents.maximumFiles
        // Include trashed children, which are ineligible for the move.
        let url = Self.driveURL("/drive/v3/files", query: [
            .init(name: "q", value: "'\(folder)' in parents"), .init(name: "spaces", value: "drive"),
            .init(name: "fields", value: "nextPageToken,incompleteSearch,files(id)"), .init(name: "pageSize", value: String(limit + 1))
        ])
        let data = try await send(url, grant: connection.grant, limit: 4_096)
        guard let reply = try? JSONDecoder().decode(Inventory.self, from: data), reply.files.count <= limit,
              reply.nextPageToken == nil, reply.incompleteSearch != true else { throw GoogleDriveFailure.moveFolderNotEmpty }
        let ids = reply.files.map(\.id)
        guard Set(ids).count == ids.count, ids.allSatisfy({ $0 != folder && GoogleDriveDesktopPicker.validFileID($0) })
        else { throw GoogleDriveFailure.moveFolderNotEmpty }
        return ids.sorted()
    }

    func checkedMoveFolderMember(_ id: String, in folder: String, connection: Connection) async throws -> GoogleDriveItemRevision {
        let item: Metadata
        do { item = try await metadata(id, grant: connection.grant, for: .paneMove) }
        catch GoogleDriveFailure.unsupportedItem { throw GoogleDriveFailure.moveFolderNotEmpty }
        guard item.isChild(of: folder), !item.isFolder, item.explicitlyTrashed != true,
              let revision = item.renameObservation() else { throw GoogleDriveFailure.moveFolderNotEmpty }
        try await requirePrivateMoveItem(item, connection: connection)
        let after = try await metadata(id, grant: connection.grant, for: .paneMove)
        guard after.isChild(of: folder), after.renameObservation() == revision, after.shared == false, after.explicitlyTrashed != true,
              after.name.utf8.elementsEqual(revision.name.utf8) else { throw GoogleDriveFailure.changed }
        return revision
    }

    func observeMoveFolders(_ intent: GoogleDriveMoveIntent, connection: Connection) async throws -> [String: Metadata] {
        try intent.validate()
        let root = try await metadata("root", grant: connection.grant, for: .paneMove, resolvingAccountRoot: true)
        guard root.id == intent.sourceTrail.first, root.isFolder else { throw GoogleDriveFailure.changed }
        try await requirePrivateMoveItem(root, connection: connection)
        var observed = [root.id: root]
        for trail in [intent.sourceTrail, intent.destinationTrail] {
            for (parent, id) in zip(trail, trail.dropFirst()) {
                try Task.checkCancellation()
                if let folder = observed[id] {
                    guard folder.isChild(of: parent) else { throw GoogleDriveFailure.changed }
                    continue
                }
                let folder = try await metadata(id, grant: connection.grant, for: .paneMove)
                guard folder.isFolder, folder.isChild(of: parent) else { throw GoogleDriveFailure.changed }
                try await requirePrivateMoveItem(folder, connection: connection)
                observed[id] = folder
            }
        }
        return observed
    }

    struct MovePermissions: Decodable {
        struct Permission: Decodable {
            let id: String
            let type: String
            let role: String
            let deleted: Bool?
            let view: String?
            let pendingOwner: Bool?
        }
        let permissions: [Permission]
        let nextPageToken: String?
    }

    func requirePrivateMoveItem(_ item: Metadata, connection: Connection) async throws {
        guard item.shared == false, item.ownedByMe == true, item.driveId == nil,
              !item.isFolder || item.inheritedPermissionsDisabled == false else { throw GoogleDriveFailure.moveSharingUnconfirmed }
        let url = Self.driveURL("/drive/v3/files/\(item.id)/permissions", query: [
            .init(name: "fields", value: "permissions(id,type,role,deleted,view,pendingOwner),nextPageToken"),
            .init(name: "pageSize", value: "2"), .init(name: "includePermissionsForView", value: "published")
        ])
        let data = try await send(url, grant: connection.grant, limit: 4_096)
        guard let result = try? JSONDecoder().decode(MovePermissions.self, from: data),
              result.nextPageToken == nil, result.permissions.count == 1, let owner = result.permissions.first,
              owner.type == "user", owner.role == "owner", owner.id == connection.account,
              owner.deleted != true, owner.view == nil, owner.pendingOwner != true else { throw GoogleDriveFailure.moveSharingUnconfirmed }
    }

    func publishNewItem(_ item: NewItem, named name: String, on page: GoogleDriveFolderPage,
                                history: GoogleDriveCopyHistory,
                                uploadedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                localUploadRoots: (@MainActor @Sendable () throws -> [URL])? = nil,
                                requiringVacantName: Bool = false) async throws -> GoogleDriveCopyOutcome {
        guard let shown = listing(for: page), let destination = shown.destination else { throw GoogleDriveFailure.unsupportedItem }
        return try await publishNewItem(item, named: name, in: destination, history: history, shown: shown,
            uploadedBytes: uploadedBytes, localUploadRoots: localUploadRoots, requiringVacantName: requiringVacantName)
    }

    struct CheckedCopy: Sendable {
        let deadline: ContinuousClock.Instant
        let isCurrent: @MainActor @Sendable () -> Bool
        let sourceIDs: Set<String>
        let recheck: @Sendable (Int?, ContinuousClock.Instant) async throws -> Data?

        init(deadline: ContinuousClock.Instant, isCurrent: @escaping @MainActor @Sendable () -> Bool,
             sourceIDs: Set<String> = [], recheck: @escaping @Sendable (Int?, ContinuousClock.Instant) async throws -> Data?) {
            self.deadline = deadline
            self.isCurrent = isCurrent
            self.sourceIDs = sourceIDs
            self.recheck = recheck
        }

        func requireCurrent() async throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline, await isCurrent() else { throw GoogleDriveFailure.changed }
        }

        func validate() async throws {
            _ = try await recheck(nil, deadline)
        }

        func readFile(_ index: Int) async throws -> Data {
            guard let bytes = try await recheck(index, deadline) else { throw GoogleDriveFailure.changed }
            return bytes
        }
    }

    enum NewItem {
        case text(Data, confirming: (@MainActor @Sendable () -> Bool)? = nil)
        case folder, localFile(GoogleDriveLocalUpload, LocalFileSystem, (any Sendable)?)
        case driveFile(FileReadSelection, requireCurrentPanes: (@Sendable () async throws -> Void)? = nil)
        case folderSource(GoogleDriveLocalFolderUpload, LocalFileSystem, (any Sendable)?)
        case folderChild(GoogleDriveLocalUpload, GoogleDriveLocalFolderUpload, LocalFileSystem, (any Sendable)?)
        case checkedFolder(CheckedCopy)
        case checkedFileCopy(CheckedCopy, Int)

        var draftConfirmation: (@MainActor @Sendable () -> Bool)? {
            if case .text(_, let confirming) = self { return confirming }
            return nil
        }

        var checkedCopy: CheckedCopy? {
            switch self {
            case .checkedFolder(let copy), .checkedFileCopy(let copy, _): copy
            default: nil
            }
        }

        var kind: GoogleDriveCopyIntent.Kind {
            switch self {
            case .text: .text
            case .folder, .folderSource, .checkedFolder: .folder
            case .localFile(let selection, _, _): selection.byteCount > GoogleDriveLocalUpload.maximumBytes ? .largeFile : .file
            case .driveFile, .folderChild, .checkedFileCopy: .file
            }
        }
    }

    enum NewItemBody {
        case folder, buffered(Data), staged(ProviderStagedTransferBody)

        var facts: (count: Int, digest: Data) {
            switch self {
            case .folder: (0, Data(SHA256.hash(data: Data())))
            case .buffered(let data): (data.count, Data(SHA256.hash(data: data)))
            case .staged(let body): (body.length, body.digest)
            }
        }

        func closeAndDrain() async {
            if case .staged(let body) = self { await body.closeAndDrain() }
        }
    }

    func publishNewItem(_ item: NewItem, named name: String, in destination: GoogleDriveCopyDestination,
                                history: GoogleDriveCopyHistory, shown: FolderListing? = nil,
                                uploadedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                localUploadRoots: (@MainActor @Sendable () throws -> [URL])? = nil,
                                requiringVacantName: Bool = false,
                                recordVerified: ((GoogleDriveCopyIntent) -> Void)? = nil)
        async throws -> GoogleDriveCopyOutcome {
        guard GoogleDriveCopyHistory.validName(name) else { throw GoogleDriveFailure.invalidCopyName }
        guard destination.allowsPublication, let captured = connection, generation == destination.session, captured.binding == destination.accountBinding,
              pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }

        let connection = try await prepareConnection(captured, generation: current)
        let initial = try await observeCopyDestination(destination, shown: shown, connection: connection, generation: current)
        try checkFolderSelection(shown, generation: current)
        guard initial.matches(destination) else { throw GoogleDriveFailure.changed }
        let checkingName = requiringVacantName || item.checkedCopy != nil
        if checkingName {
            try await requireVacantOwnedItemName(name, in: destination.fileID, grant: connection.grant)
        }
        try await item.checkedCopy?.requireCurrent()
        let contents: NewItemBody
        switch item {
        case .text(let data, _): contents = .buffered(data)
        case .folder, .folderSource, .checkedFolder: contents = .folder
        case .localFile(let selection, let fileSystem, let lifetime):
            let roots = try await localUploadRoots?() ?? []
            if selection.byteCount > GoogleDriveLocalUpload.maximumBytes {
                let spool = try await ProviderTransferSpool.openGoogleDrive(in: history.stateDirectory, expectedBytes: selection.byteCount, for: .upload)
                do {
                    contents = .staged(try await fileSystem.captureGoogleDriveUpload(selection, in: spool, retaining: lifetime, excluding: roots))
                } catch {
                    await spool.closeAndDrain()
                    throw error
                }
            } else {
                contents = .buffered(try await fileSystem.readGoogleDriveUpload(selection, retaining: lifetime, excluding: roots))
            }
        case .driveFile(let source, let requireCurrentPanes):
            if let requireCurrentPanes {
                try await requireCurrentPanes()
                try await validateBrowserRoute(source.folder, connection: connection, generation: current)
            }
            let checked = try await checkedDuplicateSource(source, grant: connection.grant, generation: current)
            let (data, reread) = try await readBlob(checked, for: source, grant: connection.grant,
                generation: current, maximum: GoogleDriveLocalUpload.maximumBytes)
            guard reread.canDuplicateFile else { throw GoogleDriveFailure.changed }
            contents = .buffered(data)
        case .folderChild(let file, let folder, let fileSystem, let lifetime):
            if let localUploadRoots {
                try await fileSystem.validateGoogleDriveFolderUpload(folder, retaining: lifetime, excluding: try await localUploadRoots())
            }
            contents = .buffered(try await fileSystem.readGoogleDriveUpload(file, retaining: lifetime))
        case .checkedFileCopy(let copy, let index):
            contents = .buffered(try await copy.readFile(index))
        }
        do {
            let outcome = try await submitNewItem(item, body: contents, named: name, to: destination, in: shown,
                connection: connection, generation: current, attempt: attempt, history: history, uploadedBytes: uploadedBytes,
                localUploadRoots: localUploadRoots, checkingName: checkingName, recordVerified: recordVerified)
            await contents.closeAndDrain()
            return outcome
        } catch {
            await contents.closeAndDrain()
            throw error
        }
    }

    func submitNewItem(_ item: NewItem, body: NewItemBody, named name: String, to destination: GoogleDriveCopyDestination,
                               in shown: FolderListing?, connection: Connection, generation current: UUID, attempt: UUID,
                               history: GoogleDriveCopyHistory, uploadedBytes: (@Sendable (Int, Int) async -> Void)?,
                               localUploadRoots: (@MainActor @Sendable () throws -> [URL])?,
                               checkingName: Bool,
                               recordVerified: ((GoogleDriveCopyIntent) -> Void)?)
        async throws -> GoogleDriveCopyOutcome {
        try checkFolderSelection(shown, generation: current)
        let fileID = try await allocateFileID(grant: connection.grant)
        try checkFolderSelection(shown, generation: current)
        if case .driveFile(let source, _) = item, fileID == source.item.id { throw GoogleDriveFailure.changed }
        guard item.checkedCopy?.sourceIDs.contains(fileID) != true else { throw GoogleDriveFailure.changed }
        let facts = body.facts
        let intent = GoogleDriveCopyIntent(version: 1, id: attempt, accountBinding: destination.accountBinding,
            folderID: destination.fileID, fileID: fileID, name: name,
            byteCount: facts.count, digest: facts.digest, kind: item.kind)
        let review = GoogleDriveCopyReview(intent: intent)
        let upload = switch body {
        case .folder: try Self.newItemRequest(intent, contents: nil)
        case .buffered(let data): try Self.newItemRequest(intent, contents: data)
        case .staged: try GoogleDriveResumableUpload.start(metadata: Self.newItemMetadata(intent), length: facts.count)
        }
        let receipt = try await history.add(intent)
        do {
            if checkingName {
                try await requireVacantOwnedItemName(name, in: destination.fileID, grant: connection.grant)
            }
            try await revalidateNewItem(item, in: destination, shown: shown, connection: connection, generation: current,
                localUploadRoots: localUploadRoots)
            if let confirm = item.draftConfirmation {
                guard await confirm() else { throw GoogleDriveFailure.changed }
                try checkFolderSelection(shown, generation: current)
                guard connection.grant.isCurrent else { throw GoogleDriveFailure.changed }
            }
        } catch {
            do { try await history.retire(receipt) }
            catch { return .notCreatedWithPendingRecord(review) }
            throw error
        }

        // The reserved provider ID is the only possible output of this call.
        // Any response failure is reconciled by reading that ID, never by
        // sending a second upload or searching for a matching name.
        if case .staged(let body) = body {
            try? await submitStagedUpload(body, starting: upload, fileID: fileID, item: item, destination: destination,
                shown: shown, connection: connection, generation: current, localUploadRoots: localUploadRoots, uploadedBytes: uploadedBytes)
        } else {
            _ = try? await send(upload, grant: connection.grant, limit: 32 << 10)
        }
        do {
            try check(generation: current)
            try await verify(intent, grant: connection.grant, generation: current)
        } catch { return .needsReview(review) }
        recordVerified?(intent)
        return await acknowledgeVerifiedCreation(receipt, history: history)
    }

    func acknowledgeVerifiedCreation(_ receipt: GoogleDriveCopyHistory.Reservation,
                                              history: GoogleDriveCopyHistory) async -> GoogleDriveCopyOutcome {
        let cleared = (try? await history.retire(receipt)) != nil
        let intent = receipt.intent
        return .created(id: intent.fileID, name: intent.name, privateRecordPending: !cleared)
    }

    func revalidateNewItem(_ item: NewItem, in destination: GoogleDriveCopyDestination, shown: FolderListing?,
                                   connection: Connection, generation current: UUID,
                                   localUploadRoots: (@MainActor @Sendable () throws -> [URL])? = nil) async throws {
        try checkFolderSelection(shown, generation: current)
        let roots = try await localUploadRoots?() ?? []
        switch item {
        case .localFile(let selection, let fileSystem, let lifetime):
            try await fileSystem.validateGoogleDriveUpload(selection, retaining: lifetime, excluding: roots)
        case .driveFile(let source, let requireCurrentPanes):
            if requireCurrentPanes != nil { try await validateBrowserRoute(source.folder, connection: connection, generation: current) }
            _ = try await checkedDuplicateSource(source, grant: connection.grant, generation: current)
        case .folderSource(let folder, let fileSystem, let lifetime),
             .folderChild(_, let folder, let fileSystem, let lifetime):
            try await fileSystem.validateGoogleDriveFolderUpload(folder, retaining: lifetime, excluding: roots)
        case .folder, .text, .checkedFolder, .checkedFileCopy: break
        }
        let fresh = try await observeCopyDestination(destination, shown: shown, connection: connection, generation: current)
        if case .driveFile(let source, let requireCurrentPanes?) = item {
            try await requireCurrentPanes()
            try checkFolderSelection(source.folder, generation: current)
        }
        if let copy = item.checkedCopy {
            try await copy.validate()
            try await copy.requireCurrent()
        }
        if let localUploadRoots {
            let freshRoots = try await localUploadRoots()
            guard Set(freshRoots) == Set(roots) else { throw GoogleDriveFailure.localUploadChanged }
        }
        try checkFolderSelection(shown, generation: current)
        guard fresh.matches(destination), connection.grant.isCurrent else { throw GoogleDriveFailure.changed }
    }

    func submitStagedUpload(_ body: ProviderStagedTransferBody, starting request: URLRequest, fileID: String,
                                    item: NewItem, destination: GoogleDriveCopyDestination, shown: FolderListing?,
                                    connection: Connection, generation current: UUID,
                                    localUploadRoots: (@MainActor @Sendable () throws -> [URL])?,
                                    uploadedBytes: (@Sendable (Int, Int) async -> Void)?) async throws {
        try checkFolderSelection(shown, generation: current)
        let opened = try await transport.resumableReply(authorized(request, grant: connection.grant))
        let session = try GoogleDriveResumableUpload(started: opened)
        var sentDigest = SHA256()
        for start in stride(from: 0, to: body.length, by: GoogleDriveResumableUpload.maximumChunkBytes) {
            try checkFolderSelection(shown, generation: current)
            let end = min(start + GoogleDriveResumableUpload.maximumChunkBytes, body.length)
            let data = try await body.readUploadPart(start..<end)
            sentDigest.update(data: data)
            if end == body.length, Data(sentDigest.finalize()) != body.digest { throw GoogleDriveFailure.changed }
            if start == 0 || end == body.length {
                try await revalidateNewItem(item, in: destination, shown: shown, connection: connection, generation: current,
                    localUploadRoots: localUploadRoots)
            }
            try checkFolderSelection(shown, generation: current)
            let request = try session.put(data, range: start..<end, total: body.length)
            let acknowledged = try await transport.resumableReply(authorized(request, grant: connection.grant))
            try checkFolderSelection(shown, generation: current)
            try session.requireAcknowledgement(acknowledged, through: end, total: body.length, reservedID: fileID)
            await uploadedBytes?(end, body.length)
        }
    }

    func observeCopyDestination(_ destination: GoogleDriveCopyDestination, shown: FolderListing?,
                                        connection: Connection, generation current: UUID) async throws -> Metadata {
        if let uploaded = destination.uploadedFolder {
            guard let shown else { throw GoogleDriveFailure.changed }
            return try await observeUploadedFolder(uploaded, shown: shown, connection: connection, generation: current)
        }
        if let folder = destination.boundFolder {
            return try await validatePublicationFolder(folder, connection: connection, generation: current)
        }
        if let currentFolder = try await validateBrowserRoute(shown, connection: connection, generation: current) {
            return currentFolder
        }
        return try await metadata(destination.fileID, grant: connection.grant, for: .copyFolder, in: directParent(of: shown))
    }

    func observeUploadedFolderDestination(_ folder: GoogleDriveUploadedFolder, shown: FolderListing,
                                                  generation current: UUID) async throws -> GoogleDriveCopyDestination {
        guard pending == nil, let captured = connection else { throw GoogleDriveFailure.changed }
        let attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        let fresh = try await observeUploadedFolder(folder, shown: shown, connection: connection, generation: current)
        guard let version = fresh.version, !version.isEmpty else { throw GoogleDriveFailure.changed }
        return .init(name: fresh.name, fileID: fresh.id, version: version, accountBinding: connection.binding,
            session: current, allowsPublication: true, uploadedFolder: folder)
    }

    func observeUploadedFolder(_ folder: GoogleDriveUploadedFolder, shown: FolderListing,
                                       connection: Connection, generation current: UUID) async throws -> Metadata {
        try checkFolderSelection(shown, generation: current)
        guard !folder.publications.isEmpty, folder.parent.trail.count + folder.publications.count <= Self.maximumFolderDepth else {
            throw GoogleDriveFailure.changed
        }
        var parent = try await validatePublicationFolder(folder.parent, connection: connection, generation: current)
        var visited = Set(folder.parent.trail.map(\.id) + [parent.id])
        for intent in folder.publications {
            guard intent.kind == .folder, intent.accountBinding == connection.binding,
                  parent.id == intent.folderID, parent.canCreateDraft, visited.insert(intent.fileID).inserted
            else { throw GoogleDriveFailure.changed }
            let child = try await metadata(intent.fileID, grant: connection.grant, for: .uploadedFolder, in: parent.id)
            try checkFolderSelection(shown, generation: current)
            guard child.canCreateDraft, child.matches(intent), child.name.utf8.elementsEqual(intent.name.utf8) else {
                throw GoogleDriveFailure.changed
            }
            parent = child
        }
        return parent
    }

    func checkedDuplicateSource(_ source: FileReadSelection, grant: Grant,
                                        generation current: UUID) async throws -> Metadata {
        try checkFolderSelection(source.folder, generation: current)
        let fresh = try await metadata(source.item.id, grant: grant, in: source.parent)
        try checkFolderSelection(source.folder, generation: current)
        guard fresh.canDuplicateFile, fresh.name.utf8.elementsEqual(source.item.name.utf8),
              fresh.downloadableRevision == source.item.downloadableRevision else {
            throw GoogleDriveFailure.changed
        }
        return fresh
    }

    public func verifyCopy(_ review: GoogleDriveCopyReview, in destination: GoogleDriveCopyDestination,
                           history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        guard let connection, connection.binding == review.intent.accountBinding,
              connection.binding == destination.accountBinding, generation == destination.session else {
            throw GoogleDriveFailure.accountChanged
        }
        guard review.intent.sharedDriveID == nil, destination.fileID == review.intent.folderID else { throw GoogleDriveFailure.changed }
        return try await verifyRecordedCopy(review, connection: connection, history: history)
    }

    /// Local review records for this exact current folder and account.
    public func copyReviews(in page: GoogleDriveFolderPage, history: GoogleDriveCopyHistory) async throws -> [GoogleDriveCopyReview] {
        if page.isSharedDriveBrowser {
            guard let captured = connection, let shown = displayedSharedDrivePage(page, for: captured),
                  let drive = shown.route.trail.first, let folder = shown.route.trail.last else {
                throw GoogleDriveFailure.changed
            }
            let current = generation
            let records = try await history.pendingCopies()
            let live = try requireConnection(captured.binding, generation: current)
            guard displayedSharedDrivePage(page, for: live) != nil else { throw GoogleDriveFailure.changed }
            return records.filter { $0.intent.sharedDriveID == drive.id && $0.intent.folderID == folder.id
                && $0.intent.accountBinding == captured.binding }
        }
        guard let shown = listing(for: page), let connection, connection.grant.isCurrent || connection.signIn != nil else {
            throw GoogleDriveFailure.changed
        }
        let current = generation
        let available = try await history.pendingCopies()
        try checkFolderSelection(shown, generation: current)
        return available.filter { $0.intent.sharedDriveID == nil && $0.intent.folderID == shown.current.id
            && $0.intent.accountBinding == connection.binding }
    }

    /// Shows this connected account's local records without acquiring a
    /// provider browse or write slot, including from the collection pages.
    public func accountCopyActivity(in page: GoogleDriveFolderPage,
                                    history: GoogleDriveCopyHistory) async throws -> [GoogleDriveCopyActivity] {
        guard let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let records = try await history.pendingCopies()
        let live = try requireConnection(captured.binding, generation: current)
        let folder = try accountCopyFolder(in: page, connection: live)
        return records.filter { $0.intent.accountBinding == live.binding }.map { review in
            .init(review: review, isInCurrentFolder: folder?.id == review.intent.folderID
                  && folder?.driveID == review.intent.sharedDriveID)
        }
    }

    public func accountRenameActivity(in page: GoogleDriveFolderPage,
                                      history: GoogleDriveRenameHistory) async throws -> [GoogleDriveRenameActivity] {
        guard let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let available = try await history.pending(in: captured.binding)
        let live = try requireConnection(captured.binding, generation: current)
        let folder = try accountCopyFolder(in: page, connection: live)
        return available.map { .init(review: $0, isInCurrentFolder: folder?.driveID == $0.intent.sharedDriveID
                                     && folder?.id == $0.intent.folderID) }
    }

    public func accountTrashActivity(in page: GoogleDriveFolderPage,
                                     history: GoogleDriveTrashHistory) async throws -> [GoogleDriveTrashActivity] {
        guard let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let available = try await history.pending(in: captured.binding)
        let live = try requireConnection(captured.binding, generation: current)
        let folder = try accountCopyFolder(in: page, connection: live)
        return available.map { review in
            let canVerify = if let drive = review.intent.sharedDriveID {
                page.namePrefix == nil && !page.starredOnly && folder?.driveID == drive && folder?.id == review.intent.folderID
            } else {
                page.isTrash || (review.action == .moveToTrash && folder?.driveID == nil && folder?.id == review.intent.folderID)
            }
            return .init(review: review, canVerify: canVerify)
        }
    }

    public func accountMoveActivity(in page: GoogleDriveFolderPage,
                                     history: GoogleDriveMoveHistory) async throws -> [GoogleDriveMoveActivity] {
        guard let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let records = try await history.pending(in: captured.binding)
        let live = try requireConnection(captured.binding, generation: current)
        _ = try accountCopyFolder(in: page, connection: live)
        return records.map { review in
            let available = (try? requireMoveReviewVisit(review.intent, in: page, connection: live, generation: current)) != nil
            return .init(review: review, canVerify: available)
        }
    }

    public func forgetAccountMoveReview(_ review: GoogleDriveMoveReview, in page: GoogleDriveFolderPage,
                                        history: GoogleDriveMoveHistory) async throws {
        guard let captured = connection, captured.binding == review.intent.accountBinding else { throw GoogleDriveFailure.accountChanged }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let record = try await history.reserveReview(review)
        let live = try requireConnection(captured.binding, generation: current)
        _ = try accountCopyFolder(in: page, connection: live)
        try await history.retire(record)
    }

    public func forgetAccountTrashReview(_ review: GoogleDriveTrashReview, in page: GoogleDriveFolderPage,
                                        history: GoogleDriveTrashHistory) async throws {
        guard let captured = connection, captured.binding == review.intent.accountBinding else { throw GoogleDriveFailure.accountChanged }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let record = try await history.reserveReview(review)
        let live = try requireConnection(captured.binding, generation: current)
        _ = try accountCopyFolder(in: page, connection: live)
        try await history.retire(record)
    }

    public func forgetAccountRenameReview(_ review: GoogleDriveRenameReview, in page: GoogleDriveFolderPage,
                                          history: GoogleDriveRenameHistory) async throws {
        guard let captured = connection, captured.binding == review.intent.accountBinding else { throw GoogleDriveFailure.accountChanged }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let record = try await history.reserveReview(review)
        let live = try requireConnection(captured.binding, generation: current)
        _ = try accountCopyFolder(in: page, connection: live)
        try await history.retire(record)
    }

    public func forgetAccountCopyReview(_ review: GoogleDriveCopyReview, in page: GoogleDriveFolderPage,
                                        history: GoogleDriveCopyHistory) async throws {
        try Task.checkCancellation()
        guard let captured = connection, captured.binding == review.intent.accountBinding else {
            throw GoogleDriveFailure.accountChanged
        }
        let current = generation
        _ = try accountCopyFolder(in: page, connection: captured)
        let receipt = try await history.reserveReview(review)
        let live = try requireConnection(captured.binding, generation: current)
        _ = try accountCopyFolder(in: page, connection: live)
        try await history.retire(receipt)
    }

    public func pickerCopyReviews(in scope: GoogleDrivePickerCopyScope,
                                  history: GoogleDriveCopyHistory) async throws -> [GoogleDriveCopyReview] {
        guard let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        let folder = try pickerCopyFolder(in: scope, connection: captured)
        let records = try await history.pendingCopies()
        let live = try requireConnection(captured.binding, generation: current)
        guard try pickerCopyFolder(in: scope, connection: live) == folder else { throw GoogleDriveFailure.changed }
        return records.filter { $0.intent.accountBinding == live.binding && $0.intent.sharedDriveID == nil && $0.intent.folderID == folder }
    }

    public func forgetPickerCopyReview(_ review: GoogleDriveCopyReview, in scope: GoogleDrivePickerCopyScope,
                                       history: GoogleDriveCopyHistory) async throws {
        try Task.checkCancellation()
        guard let captured = connection, captured.binding == review.intent.accountBinding else { throw GoogleDriveFailure.accountChanged }
        let current = generation
        let folder = try pickerCopyFolder(in: scope, connection: captured)
        guard review.intent.sharedDriveID == nil, folder == review.intent.folderID else { throw GoogleDriveFailure.changed }
        let receipt = try await history.reserveReview(review)
        let live = try requireConnection(captured.binding, generation: current)
        guard try pickerCopyFolder(in: scope, connection: live) == folder else { throw GoogleDriveFailure.changed }
        try await history.retire(receipt)
    }

    func pickerCopyFolder(in scope: GoogleDrivePickerCopyScope, connection: Connection) throws -> String {
        guard connection.grant.access == .picker, connection.grant.isCurrent else { throw GoogleDriveFailure.changed }
        switch scope {
        case .currentPage(let page):
            guard let shown = listing(for: page) else { throw GoogleDriveFailure.changed }
            try checkFolderSelection(shown, generation: generation)
            return shown.current.id
        case .selectedFolder(let selection):
            guard selection.boundFolder == nil, selection.session == generation, selection.accountBinding == connection.binding else {
                throw GoogleDriveFailure.changed
            }
            return selection.fileID
        }
    }

    func accountCopyFolder(in page: GoogleDriveFolderPage, connection: Connection) throws
        -> (id: String, driveID: String?)? {
        guard page.showsAccountDrive, connection.grant.access == .account, let location = page.browserPath.last else {
            throw GoogleDriveFailure.changed
        }
        if page.isSharedDriveBrowser {
            guard let shown = displayedSharedDrivePage(page, for: connection) else { throw GoogleDriveFailure.changed }
            return shown.route.trail.last.map { ($0.id, shown.route.trail.first?.id) }
        }
        if page.isAccountCollection {
            guard let browser = accountCollections[location.browserID], browser.location == location,
                  browser.accountBinding == connection.binding, browser.displayed?.page.id == page.id else {
                throw GoogleDriveFailure.changed
            }
            return nil
        }
        guard browsers[location.browserID]?.accountBinding == connection.binding,
              let shown = listing(for: page), shown.current.browserLocation == location else { throw GoogleDriveFailure.changed }
        return (shown.current.id, nil)
    }

    /// Review the original editor destination even while its connected tab
    /// displays another folder. Listing receipts reads only private state.
    public func copyReviews(in folder: GoogleDrivePublicationFolder, history: GoogleDriveCopyHistory) async throws -> [GoogleDriveCopyReview] {
        guard let connection, connection.grant.isCurrent || connection.signIn != nil,
              let folderID = folder.trail.last?.id else { throw GoogleDriveFailure.changed }
        let current = generation
        _ = try registeredPublicationBrowser(for: folder, connection: connection, generation: current)
        let records = try await history.pendingCopies()
        _ = try registeredPublicationBrowser(for: folder, connection: connection, generation: current)
        return records.filter { $0.intent.sharedDriveID == nil && $0.intent.folderID == folderID
            && $0.intent.accountBinding == connection.binding }
    }

    public func verifyCopy(_ review: GoogleDriveCopyReview, in folder: GoogleDrivePublicationFolder,
                           history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome {
        guard let connection, review.intent.accountBinding == connection.binding else { throw GoogleDriveFailure.accountChanged }
        guard review.intent.sharedDriveID == nil, review.intent.folderID == folder.trail.last?.id else { throw GoogleDriveFailure.changed }
        _ = try registeredPublicationBrowser(for: folder, connection: connection, generation: generation)
        return try await verifyRecordedCopy(review, connection: connection, history: history, publicationFolder: folder)
    }

    /// Uses the current authorized folder when it is the recorded destination.
    /// A stale or different page needs a fresh folder selection.
    public func verifyCopy(_ review: GoogleDriveCopyReview, in page: GoogleDriveFolderPage,
                           history: GoogleDriveCopyHistory) async throws -> GoogleDriveCopyOutcome? {
        if page.isSharedDriveBrowser {
            let read = try beginSharedDriveRead(in: page)
            defer { finishSharedDriveRead(read); if pending == read.attempt { pending = nil } }
            guard review.intent.sharedDriveID == read.drive.id, review.intent.folderID == read.folder.id else { return nil }
            guard review.intent.accountBinding == read.connection.binding else { throw GoogleDriveFailure.accountChanged }
            pending = read.attempt
            let receipt = try await history.reserveReview(review)
            let live = try await prepareConnection(read.connection, generation: read.generation)
            _ = try await verifySharedDriveCreation(review.intent, in: .init(read: read), grant: live.grant)
            return await acknowledgeVerifiedCreation(receipt, history: history)
        }
        guard review.intent.sharedDriveID == nil, let shown = listing(for: page), shown.current.id == review.intent.folderID,
              let connection, connection.grant.isCurrent || connection.signIn != nil else { return nil }
        guard connection.binding == review.intent.accountBinding else { throw GoogleDriveFailure.accountChanged }
        return try await verifyRecordedCopy(review, connection: connection, history: history, shown: shown)
    }

    func verifyRecordedCopy(_ review: GoogleDriveCopyReview, connection: Connection,
                                    history: GoogleDriveCopyHistory, shown: FolderListing? = nil,
                                    publicationFolder: GoogleDrivePublicationFolder? = nil) async throws -> GoogleDriveCopyOutcome {
        guard pending == nil else { throw GoogleDriveFailure.serviceUnavailable }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let receipt = try await history.reserveReview(review)
        let connection = try await prepareConnection(connection, generation: current)
        func verifyRoute() async throws {
            if let publicationFolder {
                _ = try await validatePublicationFolder(publicationFolder, connection: connection, generation: current)
            } else {
                try await validateBrowserRoute(shown, connection: connection, generation: current)
            }
        }
        try await verifyRoute()
        try await verify(review.intent, grant: connection.grant, generation: current)
        try await verifyRoute()
        return await acknowledgeVerifiedCreation(receipt, history: history)
    }


    public func disconnect() async {
        let closing = renewal
        closing?.task.cancel()
        generation = UUID()
        pending = nil
        offeredDocumentEdit = nil
        offeredTrashChange = nil
        offeredMove = nil
        offeredFolderColor = nil
        activeStarChanges.removeAll()
        connection = nil
        folder = nil
        browsers.removeAll()
        accountCollections.removeAll()
        sharedDriveBrowsers.removeAll()
        if let closing {
            _ = await closing.task.result
            if renewal?.id == closing.id { renewal = nil }
        }
    }

    func check(generation expected: UUID) throws {
        try Task.checkCancellation()
        guard generation == expected else { throw CancellationError() }
    }

    struct TokenResponse: Decodable {
        let access_token: String
        let token_type: String
        let scope: String
        let expires_in: Int
        let refresh_token: String?
        let refresh_token_expires_in: Int?
    }
    struct AccountResponse: Decodable {
        struct User: Decodable {
            let permissionId: String
            private let displayName: String?
            private let emailAddress: String?

            private enum CodingKeys: String, CodingKey {
                case permissionId, displayName, emailAddress
            }

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                permissionId = try values.decode(String.self, forKey: .permissionId)
                displayName = try? values.decodeIfPresent(String.self, forKey: .displayName)
                emailAddress = try? values.decodeIfPresent(String.self, forKey: .emailAddress)
            }

            var displayLabel: String? {
                if let name = Self.visibleLabel(displayName) { return name }
                guard let email = Self.visibleLabel(emailAddress),
                      !email.unicodeScalars.contains(where: CharacterSet.whitespaces.contains) else { return nil }
                let parts = email.split(separator: "@", omittingEmptySubsequences: false)
                guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
                return email
            }

            private static func visibleLabel(_ value: String?) -> String? {
                guard let value, (1...200).contains(value.utf8.count),
                      !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      !value.unicodeScalars.contains(where: CharacterSet.newlines.contains) else { return nil }
                let trimmed = value.trimmingCharacters(in: .whitespaces)
                return trimmed.isEmpty ? nil : trimmed
            }
        }
        struct StorageQuota: Decodable {
            let usage: String?, limit: String?
            let usageInDrive: String?, usageInDriveTrash: String?

            private enum CodingKeys: String, CodingKey { case usage, limit, usageInDrive, usageInDriveTrash }

            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                usage = try values.decodeIfPresent(String.self, forKey: .usage)
                limit = try values.decodeIfPresent(String.self, forKey: .limit)
                usageInDrive = try? values.decode(String.self, forKey: .usageInDrive)
                usageInDriveTrash = try? values.decode(String.self, forKey: .usageInDriveTrash)
            }

            var summary: GoogleDriveStorageSummary? {
                func count(_ value: String?) -> UInt64? {
                    guard let value, (1...19).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }),
                          let bytes = Int64(value) else { return nil }
                    return UInt64(bytes)
                }
                let capacity = count(limit)
                guard let used = count(usage), limit == nil || capacity != nil else { return nil }
                return .init(usedBytes: used, limitBytes: capacity, driveBytes: count(usageInDrive),
                             trashedBytes: count(usageInDriveTrash))
            }
        }
        let user: User
        let storageQuota: StorageQuota?

        private enum CodingKeys: String, CodingKey { case user, storageQuota }
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            user = try values.decode(User.self, forKey: .user)
            storageQuota = try? values.decode(StorageQuota.self, forKey: .storageQuota)
        }
    }

    func authorize(_ picker: GoogleDriveDesktopPicker, callback: GoogleDriveDesktopPicker.Callback,
                           clientSecret: GoogleDriveDesktopPicker.ClientSecret?,
                           generation current: UUID) async throws -> Connection {
        guard connection?.grant.access != .account, renewal == nil else { throw GoogleDriveFailure.accountChanged }
        guard picker.state == callback.attemptState else { throw GoogleDriveFailure.invalidCallback }
        let grant = try await exchange(picker.attempt, code: callback.code, access: .picker, clientSecret: clientSecret)
        try check(generation: current)
        let account: String
        do { account = try await accountProfile(grant).user.permissionId }
        catch GoogleDriveFailure.serviceUnavailable { throw GoogleDriveFailure.accountCheckUnavailable }
        catch is URLError {
            try Task.checkCancellation()
            throw GoogleDriveFailure.accountCheckUnavailable
        }
        try check(generation: current)
        if let connection, connection.account != account || connection.clientID != picker.clientID {
            throw GoogleDriveFailure.accountChanged
        }
        return .init(account: account, grant: grant, clientID: picker.clientID, items: connection?.items ?? [])
    }

    func exchange(_ attempt: GoogleDriveOAuthAttempt, code: String, access: Access,
                          clientSecret: GoogleDriveDesktopPicker.ClientSecret?) async throws -> Grant {
        try await requestGrant(parameters: [
            .init(name: "grant_type", value: "authorization_code"),
            .init(name: "code", value: code),
            .init(name: "client_id", value: attempt.clientID),
            .init(name: "redirect_uri", value: attempt.redirectURL.absoluteString),
            .init(name: "code_verifier", value: attempt.verifier),
        ], access: access, clientSecret: clientSecret)
    }

    func requestGrant(parameters input: [URLQueryItem], access: Access, clientSecret: GoogleDriveDesktopPicker.ClientSecret?,
                              retainingRefresh saved: GoogleDriveRememberedAccount? = nil) async throws -> Grant {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        var parameters = input
        if let clientSecret { parameters.append(.init(name: "client_secret", value: clientSecret.value)) }
        form.queryItems = parameters
        guard let fields = form.percentEncodedQuery else { throw GoogleDriveFailure.invalidConfiguration }
        request.httpBody = Data(fields.replacingOccurrences(of: "+", with: "%2B").utf8)
        let data: Data
        do { data = try await transport.send(request, limit: 16 << 10) }
        catch GoogleDriveFailure.serviceUnavailable { throw GoogleDriveFailure.authorizationExchangeUnavailable }
        catch is URLError {
            try Task.checkCancellation()
            throw GoogleDriveFailure.authorizationExchangeUnavailable
        }
        guard let token = try? JSONDecoder().decode(TokenResponse.self, from: data),
              !token.access_token.isEmpty, token.access_token.utf8.count <= 4_096,
              token.access_token.utf8.allSatisfy({ (33...126).contains($0) }),
              token.token_type.caseInsensitiveCompare("Bearer") == .orderedSame,
              GoogleDriveOAuthAttempt.includesExactly(access.scope, in: token.scope), (1...86_400).contains(token.expires_in) else {
            throw GoogleDriveFailure.authorizationRefused
        }
        var result = Grant(value: token.access_token, expires: .now + .seconds(token.expires_in), access: access)
        if access == .account {
            let refresh = token.refresh_token ?? saved?.refreshToken
            guard refresh.map({ (1...4_096).contains($0.utf8.count) && $0.utf8.allSatisfy({ (33...126).contains($0) }) }) ?? true,
                  token.refresh_token_expires_in.map({ (1...315_360_000).contains($0) }) ?? true else {
                throw GoogleDriveFailure.authorizationRefused
            }
            result.refreshToken = refresh
            result.refreshExpires = token.refresh_token_expires_in.map { Date().addingTimeInterval(Double($0)) }
                ?? saved?.expires
        }
        return result
    }

    func accountProfile(_ grant: Grant, storageOnly: Bool = false) async throws -> AccountResponse {
        let fields = if grant.access != .account { "user(permissionId)" }
            else if storageOnly { "user(permissionId),storageQuota(usage,limit,usageInDrive,usageInDriveTrash)" }
            else { "user(permissionId,displayName,emailAddress),storageQuota(usage,limit)" }
        let url = Self.driveURL("/drive/v3/about", query: [.init(name: "fields", value: fields)])
        let data = try await send(url, grant: grant, limit: 16 << 10)
        guard let response = try? JSONDecoder().decode(AccountResponse.self, from: data),
              !response.user.permissionId.isEmpty, response.user.permissionId.utf8.count <= 256 else {
            throw GoogleDriveFailure.authorizationRefused
        }
        return response
    }

    enum MetadataUse {
        case snapshot, copyFolder, copyOutput, browserLink, documentEdit, listFolder, star, starRemovalReadback
        case properties, propertiesWithMedia, versions, uploadedFolder
        case rename, fileActionListing, paneMove, shortcutTarget, shortcutFolder, shortcutFile, folderCopySource, myDriveLocation, folderColor, sharingDetails
        var fields: String {
            let common = "id,name,mimeType,version,isAppAuthorized,trashed"
            switch self {
            case .snapshot, .fileActionListing:
                let actionFields = self == .fileActionListing ? ",headRevisionId,ownedByMe,shared,explicitlyTrashed" : ""
                let actionCapabilities = self == .fileActionListing ? ",canRename,canTrash,canMoveItemWithinDrive,canListChildren,canEdit" : ""
                return common + ",size,modifiedTime,sha256Checksum\(actionFields),capabilities(canDownload,canCopy,canReadRevisions\(actionCapabilities))"
            case .copyFolder, .listFolder: return common + ",driveId,ownedByMe,capabilities(canAddChildren)"
            case .copyOutput: return common + ",driveId,ownedByMe,size,parents,appProperties,capabilities(canDownload)"
            case .browserLink: return common + ",webViewLink"
            case .documentEdit: return common + ",capabilities(canEdit,canModifyContent)"
            case .star: return common + ",starred"
            case .starRemovalReadback: return common + ",starred,driveId"
            case .properties: return common + ",size,createdTime,modifiedTime,starred,ownedByMe,sha256Checksum,folderColorRgb,\(GoogleDriveSession.itemStorageFields),capabilities(canDownload,canAddChildren)"
            case .propertiesWithMedia: return Self.properties.fields + "," + GoogleDriveItemProperties.Media.fields
            case .versions: return common + ",headRevisionId,size,sha256Checksum,ownedByMe,shared,driveId,contentRestrictions(readOnly),capabilities(canReadRevisions,canDownload,canModifyContent,canCopy)"
            case .uploadedFolder: return common + ",driveId,ownedByMe,size,parents,appProperties,capabilities(canAddChildren)"
            case .rename: return common + ",headRevisionId,ownedByMe,capabilities(canRename)"
            case .shortcutTarget: return common + ",shortcutDetails(targetId,targetMimeType)"
            case .shortcutFolder: return common + ",parents,driveId"
            case .shortcutFile: return common + ",parents,driveId,ownedByMe"
            case .myDriveLocation: return common + ",parents,ownedByMe"
            case .folderCopySource: return common + ",ownedByMe,shared,size,sha256Checksum,capabilities(canListChildren,canDownload,canCopy)"
            case .folderColor: return common + ",folderColorRgb,ownedByMe,shared,capabilities(canEdit)"
            case .sharingDetails: return common + ",inheritedPermissionsDisabled,capabilities(canShare)"
            case .paneMove:
                return common + ",headRevisionId,ownedByMe,shared,parents,driveId,inheritedPermissionsDisabled,explicitlyTrashed"
                    + ",capabilities(canMoveItemWithinDrive,canAddChildren,canRemoveChildren,canListChildren)"
            }
        }
    }

    func metadata(_ id: String, grant: Grant, for use: MetadataUse = .snapshot, in parent: String? = nil,
                          resolvingAccountRoot: Bool = false, observingCollection: CollectionReadSelection? = nil) async throws -> Metadata {
        guard GoogleDriveDesktopPicker.validFileID(id) else { throw GoogleDriveFailure.unsupportedItem }
        if resolvingAccountRoot {
            guard id == "root", grant.access == .account, use == .listFolder || use == .paneMove, parent == nil else {
                throw GoogleDriveFailure.unsupportedItem
            }
        }
        var fields = use.fields
        if parent != nil {
            guard observingCollection == nil else { throw GoogleDriveFailure.changed }
            fields += (use == .listFolder || use == .copyFolder) ? ",parents" : ",parents,driveId"
        } else if let observingCollection {
            guard grant.access == .account else { throw GoogleDriveFailure.unsupportedItem }
            switch observingCollection.collection {
            case .sharedWithMe:
                fields += use == .properties ? ",driveId,sharedWithMeTime" : ",ownedByMe,driveId,sharedWithMeTime"
            case .starred: fields += use == .properties || use == .star ? ",driveId" : ",driveId,starred"
            case .recent: fields += ",driveId,viewedByMeTime"
            case .trash: throw GoogleDriveFailure.unsupportedItem
            }
        }
        let url = Self.fileURL(id, query: [.init(name: "fields", value: fields)])
        let data = try await send(url, grant: grant, limit: 32 << 10)
        guard let file = try? JSONDecoder().decode(Metadata.self, from: data), resolvingAccountRoot || file.id == id,
              file.isVisible(to: grant.access) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        if let parent, !file.isChild(of: parent) { throw GoogleDriveFailure.changed }
        if let observingCollection, !file.matchesCollectionItem(observingCollection.row, in: observingCollection.collection) {
            throw GoogleDriveFailure.changed
        }
        return file
    }

    func send(_ url: URL, grant: Grant, limit: Int) async throws -> Data {
        try await send(URLRequest(url: url), grant: grant, limit: limit)
    }

    func send(_ input: URLRequest, grant: Grant, limit: Int) async throws -> Data {
        try await transport.send(authorized(input, grant: grant), limit: limit)
    }

    func authorized(_ input: URLRequest, grant: Grant) throws -> URLRequest {
        guard grant.isCurrent else { throw GoogleDriveFailure.approvalExpired }
        var request = input
        request.setValue("Bearer " + grant.value, forHTTPHeaderField: "Authorization")
        return request
    }

    func allocateFileID(grant: Grant) async throws -> String {
        struct IDs: Decodable { let ids: [String]; let space: String }
        let url = Self.driveURL("/drive/v3/files/generateIds", query: [
            .init(name: "count", value: "1"), .init(name: "space", value: "drive"), .init(name: "type", value: "files"),
        ])
        let data = try await send(url, grant: grant, limit: 4_096)
        guard let value = try? JSONDecoder().decode(IDs.self, from: data), value.space == "drive", value.ids.count == 1,
              let id = value.ids.first, GoogleDriveDesktopPicker.validFileID(id) else { throw GoogleDriveFailure.serviceUnavailable }
        return id
    }

    static let copyMarker = "traverseDraftCopy"

    static func newItemMetadata(_ intent: GoogleDriveCopyIntent) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["id": intent.fileID, "name": intent.name,
            "mimeType": intent.kind.mimeType,
            "parents": [intent.folderID], "appProperties": [copyMarker: intent.id.uuidString]])
    }

    static func newItemRequest(_ intent: GoogleDriveCopyIntent, contents: Data?) throws -> URLRequest {
        try intent.validate()
        guard (intent.kind == .folder) == (contents == nil), contents?.count ?? 0 == intent.byteCount else {
            throw GoogleDriveFailure.changed
        }
        let metadata = try newItemMetadata(intent)
        var query = [URLQueryItem(name: "fields", value: "id")]
        if intent.sharedDriveID != nil { query.append(.init(name: "supportsAllDrives", value: "true")) }
        guard let contents else {
            var request = URLRequest(url: driveURL("/drive/v3/files", query: query))
            request.httpMethod = "POST"
            request.httpBody = metadata
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            return request
        }
        let boundary = "Traverse-" + intent.id.uuidString
        guard contents.range(of: Data(boundary.utf8)) == nil else { throw GoogleDriveFailure.unsupportedItem }
        var body = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
        body.append(metadata)
        let mediaType = intent.kind == .text ? "text/plain; charset=UTF-8" : intent.kind.mimeType
        body.append(Data("\r\n--\(boundary)\r\nContent-Type: \(mediaType)\r\n\r\n".utf8))
        body.append(contents)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        query.append(contentsOf: [
            .init(name: "uploadType", value: "multipart"),
            .init(name: "useContentAsIndexableText", value: "false"),
        ])
        var request = URLRequest(url: driveURL("/upload/drive/v3/files", query: query))
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("multipart/related; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        return request
    }

    @discardableResult private func verify(_ intent: GoogleDriveCopyIntent, grant: Grant, generation current: UUID) async throws -> String {
        let before = try await publicationMetadata(intent, grant: grant)
        try check(generation: current)
        guard before.matches(intent), let version = before.version, !version.isEmpty,
              intent.sharedDriveID == nil || before.sharedDriveVersion != nil else {
            throw GoogleDriveFailure.copyNeedsReview
        }
        if intent.kind != .folder {
            var query = [URLQueryItem(name: "alt", value: "media")]
            if intent.sharedDriveID != nil { query.append(.init(name: "supportsAllDrives", value: "true")) }
            let url = Self.fileURL(intent.fileID, query: query)
            let digest: Data
            if intent.kind == .largeFile {
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                let readback = ProviderStreamDigest(length: intent.byteCount, changed: GoogleDriveFailure.changed)
                try await transport.receiveMedia(authorized(request, grant: grant), exactBytes: intent.byteCount) { data, offset in
                    try await self.check(generation: current)
                    try await readback.append(data, at: offset)
                }
                digest = try await readback.digest()
            } else {
                let media = try await send(url, grant: grant, limit: intent.byteCount)
                guard media.count == intent.byteCount else { throw GoogleDriveFailure.copyNeedsReview }
                digest = Data(SHA256.hash(data: media))
            }
            try check(generation: current)
            guard digest == intent.digest else { throw GoogleDriveFailure.copyNeedsReview }
        }
        let after = try await publicationMetadata(intent, grant: grant)
        try check(generation: current)
        guard after.matches(intent), after.version == version, after.mimeType == before.mimeType else {
            throw GoogleDriveFailure.copyNeedsReview
        }
        return version
    }

    func publicationMetadata(_ intent: GoogleDriveCopyIntent, grant: Grant) async throws -> Metadata {
        guard let drive = intent.sharedDriveID else { return try await metadata(intent.fileID, grant: grant, for: .copyOutput) }
        guard grant.access == .account else { throw GoogleDriveFailure.unsupportedItem }
        let url = Self.fileURL(intent.fileID, query: [
            .init(name: "supportsAllDrives", value: "true"), .init(name: "fields", value: MetadataUse.copyOutput.fields),
        ])
        let data = try await send(url, grant: grant, limit: 32 << 10)
        guard let item = try? JSONDecoder().decode(Metadata.self, from: data), item.isVisible(to: .account),
              item.id == intent.fileID, item.isChild(of: intent.folderID, inSharedDrive: drive) else {
            throw GoogleDriveFailure.copyNeedsReview
        }
        return item
    }

    static func fileURL(_ id: String, query: [URLQueryItem]) -> URL {
        driveURL("/drive/v3/files/" + id, query: query)
    }

    static func driveURL(_ path: String, query: [URLQueryItem]) -> URL {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "www.googleapis.com"
        parts.path = path
        parts.queryItems = query
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url!
    }

    static func browserLink(_ value: String, for id: String, isFolder: Bool) -> URL? {
        guard value.utf8.count <= 2_048, let original = URLComponents(string: value), original.scheme == "https",
              let host = original.host?.lowercased(), original.user == nil, original.password == nil,
              original.port == nil || original.port == 443 else { return nil }
        let path = original.percentEncodedPath
        let fields = original.queryItems ?? []
        var query: [URLQueryItem] = []
        if isFolder {
            guard host == "drive.google.com", path == "/drive/folders/\(id)" else { return nil }
        } else if host == "drive.google.com", path == "/open" {
            guard fields.filter({ $0.name == "id" }).map(\.value) == [id] else { return nil }
            query.append(.init(name: "id", value: id))
        } else if host == "drive.google.com" {
            guard path == "/file/d/\(id)/view" else { return nil }
        } else if host == "docs.google.com" {
            let segments = path.split(separator: "/", omittingEmptySubsequences: false)
            guard segments.count == 5, segments[0].isEmpty, segments[2] == "d", segments[3] == id,
                  ["document", "spreadsheets", "presentation", "forms", "drawings"].contains(segments[1]),
                  segments[4] == "edit" || (segments[1] == "forms" && segments[4] == "viewform") else { return nil }
        } else { return nil }

        let keys = fields.filter { $0.name.lowercased() == "resourcekey" }
        if !keys.isEmpty {
            guard keys.count == 1, let key = keys[0].value, GoogleDriveDesktopPicker.validFileID(key) else { return nil }
            query.append(.init(name: "resourcekey", value: key))
        }
        var accepted = URLComponents()
        accepted.scheme = "https"
        accepted.host = host
        accepted.percentEncodedPath = path
        accepted.queryItems = query.isEmpty ? nil : query
        return accepted.url
    }

    struct Metadata: Decodable, Sendable {
        struct ShortcutDetails: Decodable, Sendable {
            let targetId: String?
            let targetMimeType: String?
        }
        struct ContentRestriction: Decodable, Sendable { let readOnly: Bool? }
        struct Capabilities: Decodable, Sendable {
            let canDownload: Bool?
            let canCopy: Bool?
            let canShare: Bool?
            let canAddChildren: Bool?
            let canEdit: Bool?
            let canModifyContent: Bool?
            let canReadRevisions: Bool?
            let canListChildren: Bool?
            let canRename: Bool?
            let canTrash: Bool?
            let canUntrash: Bool?
            let canMoveItemWithinDrive: Bool?
            let canRemoveChildren: Bool?
        }
        let id: String
        let name: String
        let mimeType: String
        let size: String?
        let quotaBytesUsed: String?
        let folderColorRgb: String?
        let contentRestrictions: [ContentRestriction]?
        let createdTime: String?
        let modifiedTime: String?
        let version: String?
        let headRevisionId: String?
        let sha256Checksum: String?
        let isAppAuthorized: Bool?
        let trashed: Bool
        let explicitlyTrashed: Bool?
        let trashedTime: String?
        let driveId: String?
        let ownedByMe: Bool?
        let shared: Bool?
        let inheritedPermissionsDisabled: Bool?
        let sharedWithMeTime: String?
        let viewedByMeTime: String?
        let parents: [String]?
        let appProperties: [String: String]?
        let webViewLink: String?
        let starred: Bool?
        let shortcutDetails: ShortcutDetails?
        let capabilities: Capabilities?
        let imageMediaMetadata: GoogleDriveItemProperties.Media.Observation?
        let videoMediaMetadata: GoogleDriveItemProperties.Media.Observation?
        func isVisible(to access: Access) -> Bool {
            GoogleDriveDesktopPicker.validFileID(id) && (access == .account || isAppAuthorized == true)
                && !trashed && !name.isEmpty && name.utf8.count <= 1_024
        }
        var isAccountTrashItem: Bool {
            GoogleDriveDesktopPicker.validFileID(id) && trashed && explicitlyTrashed == true && ownedByMe == true && driveId == nil
                && !name.isEmpty && name.utf8.count <= 1_024 && workspaceKind != .shortcut
        }

        var hasPrivateCopyAccess: Bool { ownedByMe == true && shared == false && driveId == nil }
        var folderColor: GoogleDriveFolderColor? {
            guard isFolder, let folderColorRgb else { return nil }
            return .init(folderColorRgb)
        }
        var folderColorRevision: GoogleDriveFolderColorRevision? {
            guard hasPrivateCopyAccess, capabilities?.canEdit == true, let color = folderColor,
                  let version = sharedDriveVersion else { return nil }
            return .init(version: version, color: color)
        }

        var trashItem: GoogleDriveSelectedItem {
            .init(id: id, name: name, byteCount: byteCount, textRepresentation: nil, canPreviewImage: false, isFolder: isFolder,
                downloadableRevision: nil, workspaceExportRevision: nil, modifiedAt: GoogleDriveTimestamp.parse(modifiedTime),
                canRestoreFromTrash: restorableParent != nil, snapshotOnly: true)
        }

        var restorableParent: String? {
            guard isAccountTrashItem, capabilities?.canUntrash == true, ownedTrashWitness != nil,
                  let parents, parents.count == 1, let parent = parents.first,
                  parent != id, GoogleDriveDesktopPicker.validFileID(parent) else { return nil }
            return parent
        }

        func sharedTrashRevision(in drive: String, parent: String) -> GoogleDriveStoredFileRevision? {
            guard isChild(of: parent, inSharedDrive: drive), id != drive, id != parent, trashed, explicitlyTrashed == true,
                  capabilities?.canUntrash == true else { return nil }
            return storedFileRevision
        }

        var ownedTrashWitness: GoogleDriveTrashWitness? {
            if let file = ownedFileRevision { return .file(file) }
            guard isFolder, hasPrivateCopyAccess, headRevisionId == nil,
                  let version = sharedDriveVersion.flatMap(Int64.init) else { return nil }
            let folder = GoogleDriveTrashFolderRevision(id: id, name: name, version: version)
            return folder.isValid ? .folder(folder) : nil
        }

        var trashObservation: GoogleDriveTrashWitness? {
            guard !trashed, explicitlyTrashed != true, capabilities?.canTrash == true else { return nil }
            return ownedTrashWitness
        }

        var moveObservation: GoogleDriveItemRevision? {
            guard !trashed, explicitlyTrashed != true, shared == false,
                  capabilities?.canMoveItemWithinDrive == true, !isFolder || capabilities?.canListChildren == true else { return nil }
            return renameObservation()
        }

        func matchesTrashBaseline(_ item: GoogleDriveTrashWitness, parent: String, action: GoogleDriveTrashAction) -> Bool {
            guard name.utf8.elementsEqual(item.name.utf8) else { return false }
            return switch action {
            case .moveToTrash: isChild(of: parent) && trashObservation == item
            case .restore: restorableParent == parent && ownedTrashWitness == item
            }
        }
        func isChild(of parent: String) -> Bool { driveId == nil && parents == [parent] }
        func isChild(of parent: String, inSharedDrive drive: String) -> Bool { driveId == drive && parents == [parent] }
        var sharedDriveVersion: String? {
            guard let version, (1...20).contains(version.utf8.count), version.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return version
        }
        var isDirectlyShared: Bool {
            ownedByMe == false && driveId == nil && sharedWithMeAt != nil
                && version?.isEmpty == false && workspaceKind != .shortcut
        }
        func isMember(of collection: GoogleDriveAccountCollection) -> Bool {
            if collection == .trash { return isAccountTrashItem }
            guard isVisible(to: .account) else { return false }
            if collection == .sharedWithMe { return isDirectlyShared }
            guard driveId == nil, sharedDriveVersion != nil, workspaceKind != .shortcut else { return false }
            if collection == .recent {
                return !isFolder && lastViewedAt.map { $0.timeIntervalSince1970 > 0 } == true
            }
            return starred == true
        }
        func matchesCollectionItem(_ listed: Self, in collection: GoogleDriveAccountCollection) -> Bool {
            isMember(of: collection) && id == listed.id && name.utf8.elementsEqual(listed.name.utf8)
                && mimeType == listed.mimeType && version == listed.version
                && (collection != .sharedWithMe || sharedWithMeTime == listed.sharedWithMeTime)
        }
        var isFolder: Bool { mimeType == "application/vnd.google-apps.folder" }
        var lastViewedAt: Date? { GoogleDriveTimestamp.parse(viewedByMeTime) }
        var sharedWithMeAt: Date? { GoogleDriveTimestamp.parse(sharedWithMeTime) }
        var canBrowseVersions: Bool {
            capabilities?.canReadRevisions == true && !isFolder && workspaceKind != .shortcut && displayedMediaType != nil
        }
        var canBrowseSharedDriveVersions: Bool {
            canBrowseVersions && sharedDriveVersion != nil && (isStoredBlob || GoogleDriveVersionFile.supportsWorkspaceHistory(for: mimeType))
        }
        var canDownloadStoredVersion: Bool { isStoredBlob && capabilities?.canDownload == true }
        func renameObservation(inSharedDrive drive: String? = nil, requiringPermission: Bool = false) -> GoogleDriveItemRevision? {
            guard !trashed, driveId == drive, drive != nil || ownedByMe == true,
                  !requiringPermission || capabilities?.canRename == true, isFolder || isStoredBlob,
                  let version = sharedDriveVersion.flatMap(Int64.init) else { return nil }
            let item = GoogleDriveItemRevision(id: id, name: name, mimeType: mimeType, headRevisionID: headRevisionId, version: version)
            return item.isValid ? item : nil
        }
        func storedRevision(inSharedDrive drive: String, includingTrashed: Bool = false) -> GoogleDriveStoredFileRevision? {
            guard driveId == drive, includingTrashed || !trashed else { return nil }
            return storedFileRevision
        }
        var ownedFileRevision: GoogleDriveStoredFileRevision? {
            guard ownedByMe == true, driveId == nil else { return nil }
            return storedFileRevision
        }
        private var storedFileRevision: GoogleDriveStoredFileRevision? {
            guard isStoredBlob, let headRevisionId,
                  let version = sharedDriveVersion.flatMap(Int64.init) else { return nil }
            let witness = GoogleDriveStoredFileRevision(id: id, name: name, mimeType: mimeType, headRevisionID: headRevisionId, version: version)
            return witness.isValid ? witness : nil
        }
        var canEditDocument: Bool {
            mimeType == "application/vnd.google-apps.document" && capabilities?.canEdit == true && capabilities?.canModifyContent == true
        }
        var canCreateDraft: Bool {
            isFolder && capabilities?.canAddChildren == true && ownedByMe == true && driveId == nil
        }
        func matches(_ destination: GoogleDriveCopyDestination) -> Bool {
            canCreateDraft && id == destination.fileID && name == destination.name && version == destination.version
        }
        func matches(_ intent: GoogleDriveCopyIntent) -> Bool {
            guard id == intent.fileID, parents == [intent.folderID],
                  appProperties?[GoogleDriveSession.copyMarker] == intent.id.uuidString else { return false }
            if let drive = intent.sharedDriveID {
                guard driveId == drive, name.utf8.elementsEqual(intent.name.utf8) else { return false }
            } else {
                guard name == intent.name, ownedByMe == true, driveId == nil else { return false }
            }
            if intent.kind == .folder { return isFolder && (size == nil || byteCount == 0) }
            guard byteCount == intent.byteCount, capabilities?.canDownload == true else { return false }
            // Drive may report a more specific MIME type for an uploaded data file.
            return intent.kind.isUploadedFile ? isStoredBlob : mimeType == intent.kind.mimeType
        }
        private var isStoredBlob: Bool {
            let parts = mimeType.split(separator: "/", omittingEmptySubsequences: false)
            return mimeType.utf8.count <= 255 && !mimeType.lowercased().hasPrefix("application/vnd.google-apps.")
                && mimeType.utf8.allSatisfy { (33...126).contains($0) }
                && parts.count == 2 && parts.allSatisfy { !$0.isEmpty }
        }
        var byteCount: Int? { size.flatMap(Int.init).flatMap { $0 >= 0 ? $0 : nil } }
        var driveQuotaBytes: UInt64? {
            guard !isFolder, workspaceKind != .shortcut, let quotaBytesUsed, let bytes = Int64(quotaBytesUsed) else { return nil }
            return UInt64(exactly: bytes)
        }
        var hasReadOnlyContent: Bool {
            !isFolder && workspaceKind != .shortcut && contentRestrictions?.contains { $0.readOnly == true } == true
        }
        var displayedMediaType: String? {
            guard mimeType.utf8.count <= 255, mimeType.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
            return mimeType.isEmpty ? nil : mimeType
        }
        var reportedMedia: GoogleDriveItemProperties.Media? {
            guard isStoredBlob else { return nil }
            if mimeType.hasPrefix("image/") { return imageMediaMetadata?.report(isVideo: false) }
            if mimeType.hasPrefix("video/") { return videoMediaMetadata?.report(isVideo: true) }
            return nil
        }
        var createdAt: Date? { GoogleDriveTimestamp.parse(createdTime) }
        private var modifiedAt: Date? { GoogleDriveTimestamp.parse(modifiedTime) }
        private var workspaceKind: GoogleDriveSelectedItem.WorkspaceKind? {
            switch mimeType {
            case "application/vnd.google-apps.document": .document
            case "application/vnd.google-apps.spreadsheet": .spreadsheet
            case "application/vnd.google-apps.presentation": .presentation
            case "application/vnd.google-apps.drawing": .drawing
            case "application/vnd.google-apps.form": .form
            case "application/vnd.google-apps.shortcut": .shortcut
            default: nil
            }
        }
        var textRepresentation: GoogleDriveSelectedItem.TextRepresentation? {
            guard capabilities?.canDownload == true else { return nil }
            switch mimeType {
            case "application/vnd.google-apps.document": return .googleDocsMarkdown
            case "application/vnd.google-apps.spreadsheet": return .googleSheetsCSV
            case "application/vnd.google-apps.presentation": return .googleSlidesText
            default:
                guard let byteCount, (0...GoogleDriveSession.maximumTextBytes).contains(byteCount),
                      mimeType.hasPrefix("text/") || mimeType == "application/json" || mimeType == "application/xml" else { return nil }
                return .originalText
            }
        }
        var canPreviewImage: Bool {
            guard capabilities?.canDownload == true, let byteCount,
                  (1...Int(ArchiveImagePreview.maximumSourceBytes)).contains(byteCount),
                  ArchiveImagePreview.supportsFilename(name) else { return false }
            return mimeType == "application/pdf" || mimeType == "application/octet-stream" || mimeType.hasPrefix("image/")
        }
        var storedSHA256: String? {
            guard isStoredBlob, let sha256Checksum, sha256Checksum.utf8.count == 64,
                  sha256Checksum.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { return nil }
            return sha256Checksum.lowercased()
        }
        var downloadableRevision: DriveDownloadRevision? {
            guard capabilities?.canDownload == true, let byteCount, (0...GoogleDriveSession.maximumDownloadBytes).contains(byteCount),
                  let version, !version.isEmpty, let storedSHA256 else { return nil }
            return .init(name: name, mimeType: mimeType, version: version, sha256: storedSHA256, byteCount: byteCount)
        }
        var canDuplicateFile: Bool {
            guard capabilities?.canCopy == true, let size = downloadableRevision?.byteCount else { return false }
            return size <= GoogleDriveLocalUpload.maximumBytes
        }
        var shortcutTarget: DriveShortcutTarget? {
            guard workspaceKind == .shortcut, driveId == nil, let details = shortcutDetails,
                  let kind = details.targetMimeType, kind != "application/vnd.google-apps.shortcut",
                  (3...255).contains(kind.utf8.count), kind.utf8.allSatisfy({ (33...126).contains($0) }),
                  kind.split(separator: "/", omittingEmptySubsequences: false).count == 2,
                  !kind.hasPrefix("/"), !kind.hasSuffix("/"), let target = details.targetId,
                  target != id, GoogleDriveDesktopPicker.validFileID(target), let version, !version.isEmpty else { return nil }
            return .init(targetID: target, version: version, mimeType: kind)
        }
        var workspaceExportRevision: WorkspaceExportRevision? {
            guard capabilities?.canDownload == true, let version, !version.isEmpty else { return nil }
            switch mimeType {
            case "application/vnd.google-apps.document", "application/vnd.google-apps.spreadsheet",
                "application/vnd.google-apps.presentation", "application/vnd.google-apps.drawing":
                return .init(name: name, mimeType: mimeType, version: version)
            default: return nil
            }
        }
        var item: GoogleDriveSelectedItem {
            .init(id: id, name: name, byteCount: byteCount, textRepresentation: textRepresentation,
                  canPreviewImage: canPreviewImage, isFolder: isFolder, downloadableRevision: downloadableRevision,
                  workspaceExportRevision: workspaceExportRevision, modifiedAt: modifiedAt, workspaceKind: workspaceKind,
                  canDuplicateFile: canDuplicateFile, starred: starred, canBrowseVersions: canBrowseVersions,
                  driveQuotaBytes: driveQuotaBytes, hasReadOnlyContent: hasReadOnlyContent, folderColor: folderColor,
                  folderDownloadVersion: isFolder ? sharedDriveVersion : nil)
        }
        func propertiesItem(starred: Bool?, collection: GoogleDriveAccountCollection? = nil) -> GoogleDriveSelectedItem {
            .init(id: id, name: name, byteCount: byteCount, textRepresentation: nil, canPreviewImage: false,
                isFolder: isFolder, downloadableRevision: nil, workspaceExportRevision: nil, modifiedAt: modifiedAt,
                lastViewedAt: collection == .recent ? lastViewedAt : nil, sharedWithMeAt: collection == .sharedWithMe ? sharedWithMeAt : nil,
                workspaceKind: workspaceKind, starred: starred, driveQuotaBytes: driveQuotaBytes,
                hasReadOnlyContent: hasReadOnlyContent, folderColor: folderColor, snapshotOnly: true)
        }
        func item(in collection: GoogleDriveAccountCollection) -> GoogleDriveSelectedItem {
            if collection == .trash { return trashItem }
            return .init(id: id, name: name, byteCount: byteCount, textRepresentation: textRepresentation,
                  canPreviewImage: false, isFolder: isFolder, downloadableRevision: nil,
                  workspaceExportRevision: nil, modifiedAt: modifiedAt, lastViewedAt: collection == .recent ? lastViewedAt : nil,
                  sharedWithMeAt: collection == .sharedWithMe ? sharedWithMeAt : nil, workspaceKind: workspaceKind,
                  starred: collection == .starred ? true : nil, snapshotOnly: true)
        }
        var sharedDriveDownloadRevision: DriveDownloadRevision? {
            guard sharedDriveVersion != nil, let revision = downloadableRevision,
                  revision.byteCount <= GoogleDriveSession.maximumBufferedDownloadBytes else { return nil }
            return revision
        }
        func sharedDriveListingItem(includingContent: Bool = false) -> GoogleDriveSelectedItem {
            let revision = includingContent ? sharedDriveDownloadRevision : nil
            let exported = includingContent && sharedDriveVersion != nil ? workspaceExportRevision : nil
            let text = revision != nil || exported != nil ? textRepresentation : nil
            var item = GoogleDriveSelectedItem(id: id, name: name, byteCount: byteCount, textRepresentation: text,
                canPreviewImage: revision != nil && canPreviewImage, isFolder: isFolder,
                downloadableRevision: revision, workspaceExportRevision: exported,
                modifiedAt: modifiedAt, workspaceKind: workspaceKind,
                canBrowseVersions: includingContent && canBrowseSharedDriveVersions,
                driveQuotaBytes: driveQuotaBytes, hasReadOnlyContent: hasReadOnlyContent)
            item.canEnterSharedDriveFolder = isFolder && capabilities?.canListChildren == true
            if includingContent, workspaceKind != .shortcut { item.sharingVersion = sharedDriveVersion }
            if includingContent && item.canEnterSharedDriveFolder { item.folderDownloadVersion = sharedDriveVersion }
            item.snapshotOnly = true
            return item
        }
    }
}

