import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
import ExplorerCore
import FileOperations
import Foundation


/// Admission, credentials and the checked listing belong to one session.
/// The browser receives only folder handles and listing metadata.
@_spi(ApplicationOwnership)
public actor WebDAVSession {
    public static let maximumDownloadBytes = CloudDownloadProducer.maximumBufferedBytes
    public static let maximumStagedDownloadBytes = 64 << 20
    static let maximumSelectedFileDownloadBytes = 256 << 20
    public static let maximumNextcloudDownloadBytes = maximumStagedDownloadBytes
    static let maximumNextcloudTrashCopyBytes = 4 << 20
    public static let maximumOwnCloudDuplicateBytes = 4 << 20
    public static let maximumOwnCloudUploadBytes = 4 << 20
    public static let maximumStandardRootUploadBytes = 4 << 20
    public static let maximumOwnCloudSingleUploadBytes = NextcloudUploadSource.maximumSingleFileBytes
    public static let maximumTextBytes = 64 << 10

    public static func acceptsFolderName(_ name: String) -> Bool { WebDAVFolderIntent.validName(name) }
    public static func acceptsFilenameQuery(_ query: String) -> Bool { WebDAVClient.filenameQuery(query) != nil }
    public static func acceptsSpaceFilenameQuery(_ query: String) -> Bool { WebDAVClient.spaceFilenameQuery(query) != nil }

    struct Connection: Sendable {
        let id: UUID
        let provider: WebDAVProvider
        let dav: WebDAVClient
        let serverChanges: WebDAVServerChanges
        let project: PersonalSpaceProjectRoute?
        let standardRootAccount: Data?
        let standardRootFolder: StandardWebDAVRootWitness?
        let standardRootFileCreation: Bool

        var reconnectIdentity: WebDAVReconnectIdentity {
            .init(server: dav.server, provider: provider, account: dav.userID, personalSpace: dav.personalSpaceBinding,
                  isProjectSpace: project != nil)
        }

        var stagedDownloadScope: WebDAVUnsharedExport? {
            project == nil ? dav.stagedDownloadScope(for: provider) : nil
        }

        var fileDownloadScope: WebDAVUnsharedExport? {
            if let project { return dav.projectDownloadScope(for: provider, route: project) }
            return stagedDownloadScope
        }

        var folderReadScope: WebDAVFolderReadScope? {
            if project != nil { return fileDownloadScope.map(WebDAVFolderReadScope.unshared) }
            if provider.usesStandardDAV && dav.fileVersionBinding == .pathAndStrongTag { return .standard }
            return dav.folderDownloadScope(for: provider).map(WebDAVFolderReadScope.unshared)
        }

        func canStageFolderRead(_ scope: WebDAVFolderReadScope) -> Bool {
            scope == .standard || fileDownloadScope.map(WebDAVFolderReadScope.unshared) == scope
        }

        func folder(at path: [String]) -> WebDAVFolderLocation {
            let name = path.last?.removingPercentEncoding ?? project?.name ?? provider.name
            return .init(connectionID: id, provider: provider, path: path, name: name)
        }

        var favorites: WebDAVFolderLocation {
            .init(connectionID: id, provider: provider, path: [], name: "Favorites", section: .favorites)
        }

        var trash: WebDAVFolderLocation {
            .init(connectionID: id, provider: provider, path: [], name: "Trash", section: .trash)
        }

        func page(for listing: WebDAVListing, collection: WebDAVFolderLocation? = nil,
                  savedNickname: String? = nil) -> WebDAVFolderPage {
            let path = listing.subject.path
            var parents = (0...path.count).map { folder(at: Array(path.prefix($0))) }
            if let collection { parents.append(collection) }
            let scope = collection == nil && !listing.isIncomplete ? fileDownloadScope : nil
            let allowsStaging = scope?.admitsFolder(listing.subject) == true
            let allowsPathBasedStaging = provider.usesStandardDAV && dav.fileVersionBinding == .pathAndStrongTag
                && collection == nil && !listing.isIncomplete
            let items = listing.children.map { row in
                WebDAVItem(row, location: row.isFolder && collection?.isSpaceNameSearch != true
                    && collection?.isOwnCloudNameSearch != true ? folder(at: row.path) : nil,
                    versionBinding: dav.fileVersionBinding, metadataOnly: collection?.isMetadataSearch == true,
                    allowsFileDownloads: project == nil || allowsStaging && scope?.admitsFile(row) == true
                        && row.path.dropLast().elementsEqual(path),
                    allowsDownloadStaging: (allowsPathBasedStaging || allowsStaging && scope?.admitsFile(row) == true)
                        && row.path.dropLast().elementsEqual(path))
            }
            let permitsFolderChanges = collection?.isOwnCloudNameSearch != true && (!provider.usesPersonalSpace
                || (project == nil && collection == nil && serverChanges.allowsPersonalFolderCreation(on: provider, depth: path.count)
                    && dav.credential.appCredential != nil
                    && dav.folderDownloadScope(for: provider)?.admitsFolder(listing.subject) == true))
            let isConnectionRoot = collection == nil && path.isEmpty
            return .init(id: UUID(), serverName: dav.server.visibleAddress, path: parents, items: items,
                isIncomplete: listing.isIncomplete, reconnectIdentity: reconnectIdentity,
                serverChanges: permitsFolderChanges ? serverChanges : .readOnly, savedNickname: savedNickname,
                observedFolder: listing.subject,
                personalFolderScope: provider.usesPersonalSpace ? scope : nil,
                standardRootAccount: isConnectionRoot ? standardRootAccount : nil,
                standardRootFolder: isConnectionRoot ? standardRootFolder : nil,
                standardRootFileCreation: isConnectionRoot && standardRootFileCreation)
        }

        func checkSearchScope(_ location: WebDAVFolderLocation) async throws {
            if case .search(let scope) = location.section {
                if project != nil {
                    guard case .spaceName = scope.filter, let proof = fileDownloadScope else { throw WebDAVFailure.changed }
                    try await dav.checkProjectDownloadScope(proof)
                }
                let root = try await dav.inspectSearchFolder(location.path, id: scope.folderID, instanceID: scope.instanceID)
                guard !location.isOwnCloudNameSearch || root.isIdentifiedUnsharedFolder else { throw WebDAVFailure.changed }
            }
        }

        func trashPage() async throws -> WebDAVFolderPage {
            let content: (items: [WebDAVItem], incomplete: Bool)
            switch provider {
            case .nextcloud:
                let result = try await dav.listTrash()
                content = (result.rows.map(WebDAVItem.init(trashed:)), result.isIncomplete)
            case .openCloud, .ownCloudInfiniteScale:
                guard provider != .ownCloudInfiniteScale || project == nil else { throw WebDAVFailure.trashUnavailable }
                let result = try await dav.listSpaceTrash(on: provider)
                content = (result.rows.map(WebDAVItem.init(trashSummary:)), result.isIncomplete)
            case .ownCloudServer:
                let result = try await dav.listOwnCloudTrash()
                content = (result.rows.map(WebDAVItem.init(trashSummary:)), result.isIncomplete)
            default: throw WebDAVFailure.trashUnavailable
            }
            return .init(id: UUID(), serverName: dav.server.visibleAddress, path: [folder(at: []), trash], items: content.items,
                isIncomplete: content.incomplete, reconnectIdentity: reconnectIdentity,
                serverChanges: provider == .nextcloud || provider == .ownCloudServer ? serverChanges : .readOnly,
                savedNickname: nil, observedFolder: nil, personalFolderScope: nil)
        }
    }

    struct ObservedConnection: Sendable {
        let client: WebDAVClient
        let observed: WebDAVListing
        var nickname: String?
        var readOnly = false
        var savedRootWriteID: Data?
        var requireSavedBinding: (@Sendable () async throws -> Void)?
    }

    let http: any WebDAVHTTP
    let login: NextcloudLogin
    let serverChanges: WebDAVServerChanges
    let originalSaveProvider: WebDAVProvider?
    var slot = ProviderSessionSlot()
    var connection: Connection?
    var page: WebDAVFolderPage?
    var tagOffer: UUID?
    var opensReadOnly = false

    public init(serverChanges: WebDAVServerChanges = .qualifiedWrites, originalSaveProvider: WebDAVProvider? = nil) {
        self.init(http: WebDAVHTTPS(), serverChanges: serverChanges, originalSaveProvider: originalSaveProvider)
    }

    #if DEBUG
    @_spi(Qualification)
    public init(serverChanges: WebDAVServerChanges = .qualifiedWrites, originalSaveProvider: WebDAVProvider? = nil,
                generatedRequest: @escaping @Sendable (URLRequest, Set<Int>, Int) async throws -> (Int, Data, String?, String?)) {
        self.init(http: GeneratedHTTP(request: generatedRequest), pollInterval: .zero, serverChanges: serverChanges,
                  originalSaveProvider: originalSaveProvider)
    }

    struct GeneratedHTTP: WebDAVHTTP {
        let request: @Sendable (URLRequest, Set<Int>, Int) async throws -> (Int, Data, String?, String?)
        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) async throws -> WebDAVHTTPResponse {
            let (status, data, etag, responseID) = try await self.request(request, statuses, limit)
            guard data.count <= limit else { throw WebDAVFailure.responseLimit }
            let isLock = request.httpMethod == "LOCK"
            let isCommentPost = request.httpMethod == "POST" && request.url?.path.contains("/remote.php/dav/comments/files/") == true
            return .init(status: status, body: data, etag: etag, createdFileID: isLock || isCommentPost ? nil : responseID,
                lockToken: isLock ? responseID : nil, contentLocation: isCommentPost ? responseID : nil)
        }
    }
    #endif

    init(http: any WebDAVHTTP, approvalTimeout: Duration = .seconds(1_200), pollInterval: Duration = .seconds(1),
         serverChanges: WebDAVServerChanges = .qualifiedWrites, originalSaveProvider: WebDAVProvider? = nil) {
        self.http = http
        login = .init(http: http, approvalTimeout: approvalTimeout, pollInterval: pollInterval)
        self.serverChanges = serverChanges
        self.originalSaveProvider = originalSaveProvider
    }

    public func setReadOnlyForNextConnection(_ readOnly: Bool) throws {
        guard connection == nil, !slot.isBusy else { throw WebDAVFailure.changed }
        opensReadOnly = readOnly
    }

    /// One request to the entered HTTPS installation, before accepting credentials.
    public func checkInstallation(at server: WebDAVServer, provider: WebDAVProvider) async throws -> WebDAVInstallationStatus {
        guard provider.usesClassicFileAPIs || provider.usesPersonalSpace else { throw WebDAVFailure.invalidAddress }
        guard connection == nil else { throw WebDAVFailure.changed }
        return try await run { [http] in
            struct Wire: Decodable {
                let installed: Bool
                let maintenance: Bool
                let needsDbUpgrade: Bool
                let versionstring: String?
                let product: String?
                let productname: String?
                let productversion: String?
            }
            let limit = 16 << 10
            var request = URLRequest(url: try server.endpoint(["status.php"]), cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let result = try await http.send(request, reading: [200], limit: limit)
            try result.requireFullBody(tag: nil)
            guard result.body.count <= limit else { throw WebDAVFailure.responseLimit }
            guard let reply = try? JSONDecoder().decode(Wire.self, from: result.body) else { throw WebDAVFailure.unexpectedReply }
            let versionText: String
            if provider.usesPersonalSpace {
                let product = provider == .openCloud ? "OpenCloud" : "Infinite Scale"
                guard reply.product == product, reply.productname == product, let value = reply.productversion else {
                    throw WebDAVFailure.unexpectedReply
                }
                versionText = value
            } else {
                // Space servers also publish a legacy compatibility version.
                let spaceProducts = ["OpenCloud", "Infinite Scale"]
                let declaredProducts = [reply.product, reply.productname].compactMap { $0 }
                guard !declaredProducts.contains(where: spaceProducts.contains), let value = reply.versionstring else {
                    throw WebDAVFailure.unexpectedReply
                }
                versionText = value
            }
            guard versionText.utf8.count <= 48 else { throw WebDAVFailure.unexpectedReply }
            let version: String?
            if provider == .ownCloudServer, versionText.isEmpty { version = nil }
            else {
                guard versionText.range(of: #"\A[0-9]+(\.[0-9]+){1,3}([-+][A-Za-z0-9][A-Za-z0-9.+-]*)?\z"#,
                    options: .regularExpression) != nil else { throw WebDAVFailure.unexpectedReply }
                version = versionText
            }
            let state: WebDAVInstallationStatus.State
            if !reply.installed { state = .notInstalled }
            else if reply.needsDbUpgrade { state = .requiresUpgrade }
            else if reply.maintenance { state = .maintenance }
            else { state = .ready }
            return .init(version: version, state: state)
        }
    }

    public func connect(to server: WebDAVServer, matching expected: WebDAVReconnectIdentity? = nil,
                        approvalAccepted: @escaping @MainActor @Sendable () -> Void = {},
                        openingApproval open: @escaping @MainActor @Sendable (URL) -> Bool)
        async throws -> WebDAVFolderPage {
        try checkReconnectInstallation(expected, provider: .nextcloud, server: server)
        return try await connect(provider: .nextcloud, matching: expected) { [http, login] in
            let credential = try await login.approve(server, open: open)
            try Task.checkCancellation()
            await approvalAccepted()
            try Task.checkCancellation()
            return try await WebDAVClient.connect(to: server, credential: credential, http: http)
        }
    }

    public func connectOpenCloud(to server: WebDAVServer, matching expected: WebDAVReconnectIdentity? = nil,
                                 approvalAccepted: @escaping @MainActor @Sendable () -> Void = {},
                                 confirmingIdentityProvider confirm: @escaping @MainActor @Sendable (String) async -> Bool,
                                 openingApproval open: @escaping @MainActor @Sendable (URL) -> Bool) async throws
        -> WebDAVFolderPage {
        try checkReconnectInstallation(expected, provider: .openCloud, server: server)
        return try await connect(provider: .openCloud, matching: expected) { [http] in
            let credential = try await OpenCloudBrowserSignIn(http: http).approve(server,
                confirmingIdentityProvider: confirm, approvalAccepted: approvalAccepted, openingApproval: open)
            return try await WebDAVClient.connectPersonalSpace(on: server, credential: credential, provider: .openCloud, http: http)
        }
    }

    public func connectNextcloud(to server: WebDAVServer, username: String, appPassword: String,
                                 matching expected: WebDAVReconnectIdentity? = nil) async throws -> WebDAVFolderPage {
        try await connectWithCredential(to: server, username: username, secret: appPassword, provider: .nextcloud, matching: expected)
    }

    public func connectOwnCloud(to server: WebDAVServer, username: String, appPassword: String,
                                matching expected: WebDAVReconnectIdentity? = nil) async throws -> WebDAVFolderPage {
        try await connectWithCredential(to: server, username: username, secret: appPassword, provider: .ownCloudServer, matching: expected)
    }

    public func connectPersonalSpace(on server: WebDAVServer, provider: WebDAVProvider,
                                     username: String, appToken: String,
                                     matching expected: WebDAVReconnectIdentity? = nil) async throws -> WebDAVFolderPage {
        guard provider.usesPersonalSpace else { throw WebDAVFailure.personalSpaceUnavailable }
        return try await connectWithCredential(to: server, username: username, secret: appToken, provider: provider, matching: expected)
    }

    func connectWithCredential(to server: WebDAVServer, username: String, secret: String, provider: WebDAVProvider,
        observingAccount: Bool = false, matching expected: WebDAVReconnectIdentity?, allowingRootFolderCreation: Bool = false,
        allowingRootFileCreation: Bool = false)
        async throws -> WebDAVFolderPage {
        try checkReconnectInstallation(expected, provider: provider, server: server)
        let opening = try Self.credentialedConnection(to: server, username: username, secret: secret, provider: provider,
            observingAccount: observingAccount || expected != nil, http: http)
        return try await connect(provider: provider, matching: expected, allowingRootFolderCreation: allowingRootFolderCreation,
            allowingRootFileCreation: allowingRootFileCreation, opening: opening)
    }

    /// Checks only the approved server and collection. It does not install
    /// a browsing session, enumerate children, or retain the credential.
    public func testConnection(to server: WebDAVServer, provider: WebDAVProvider, username: String, secret: String) async throws {
        guard connection == nil else { throw WebDAVFailure.changed }
        let opening = try Self.credentialedConnection(to: server, username: username, secret: secret, provider: provider,
            observingAccount: false, http: http)
        try await run {
            let client = try await opening()
            let collection = try await client.inspect([], collection: true)
            guard collection.isFolder, collection.path.isEmpty else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
        }
    }

    static func credentialedConnection(to server: WebDAVServer, username: String, secret: String,
        provider: WebDAVProvider, observingAccount: Bool, http: any WebDAVHTTP) throws -> @Sendable () async throws -> WebDAVClient {
        if provider.usesStandardDAV {
            try checkStandardAddress(server, username: username, provider: provider)
        }
        let credential = try WebDAVCredential(login: username, secret: secret)
        return {
            if provider.usesStandardDAV {
                return try await WebDAVClient.connectStandard(to: server, credential: credential,
                    observingAccount: observingAccount, http: http)
            }
            if provider.usesPersonalSpace {
                return try await WebDAVClient.connectPersonalSpace(on: server, credential: credential, provider: provider, http: http)
            }
            guard provider == .nextcloud || provider == .ownCloudServer else { throw WebDAVFailure.invalidAddress }
            return try await WebDAVClient.connect(to: server, credential: credential, http: http)
        }
    }

    static let kDriveHostSuffix = ".connect.kdrive.infomaniak.com"

    public static func kDriveServer(id: String) throws -> WebDAVServer {
        guard (1...63).contains(id.utf8.count), id.utf8.allSatisfy({ (48...57).contains($0) }),
              id.utf8.contains(where: { $0 != 48 }) else { throw WebDAVFailure.invalidAddress }
        return try WebDAVServer(address: "https://\(id)\(kDriveHostSuffix)")
    }

    public static func namedWebDAVServer(for provider: WebDAVProvider, username: String,
        pCloudRegion: PCloudWebDAVRegion? = nil, kDriveID: String? = nil) throws -> WebDAVServer {
        switch provider {
        case .koofr, .pCloud, .kDrive, .fastmail:
            let parts = username.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isWhitespace) })
            else { throw WebDAVFailure.signInRequired }
            if provider == .pCloud {
                guard let pCloudRegion else { throw WebDAVFailure.invalidAddress }
                return try WebDAVServer(address: "https://\(pCloudRegion.host)")
            }
            if provider == .kDrive {
                guard let kDriveID else { throw WebDAVFailure.invalidAddress }
                return try Self.kDriveServer(id: kDriveID)
            }
            if provider == .fastmail { return try WebDAVServer(address: "https://myfiles.fastmail.com") }
            return try WebDAVServer(address: "https://app.koofr.net/dav/Koofr")
        case .hetznerStorageBox:
            let parts = username.split(separator: "-", omittingEmptySubsequences: false)
            func isNumeric(_ digits: Substring) -> Bool {
                (1...12).contains(digits.utf8.count) && digits.utf8.allSatisfy { (48...57).contains($0) }
            }
            guard (1...2).contains(parts.count), let main = parts.first, main.hasPrefix("u"), isNumeric(main.dropFirst()),
                  parts.count == 1 || parts[1].hasPrefix("sub") && isNumeric(parts[1].dropFirst(3))
            else { throw WebDAVFailure.signInRequired }
            return try WebDAVServer(address: "https://\(username).your-storagebox.de")
        default: throw WebDAVFailure.invalidAddress
        }
    }

    public func connectStandard(to collection: WebDAVServer, username: String, appCredential: String,
                                observingAccount: Bool = false, matching expected: WebDAVReconnectIdentity? = nil,
                                provider: WebDAVProvider = .standard, allowingRootFolderCreation: Bool = false,
                                allowingRootFileCreation: Bool = false) async throws
        -> WebDAVFolderPage {
        guard provider.usesStandardDAV else { throw WebDAVFailure.invalidAddress }
        if !provider.supportsSavedConnection, observingAccount || expected != nil {
            throw WebDAVFailure.standardPrincipalUnavailable
        }
        let allowsRootFolder = allowingRootFolderCreation && provider == .standard && serverChanges == .qualifiedWrites && !opensReadOnly
        let allowsRootFile = allowsRootFolder && allowingRootFileCreation
        return try await connectWithCredential(to: collection, username: username, secret: appCredential, provider: provider,
            observingAccount: observingAccount || allowsRootFolder, matching: expected, allowingRootFolderCreation: allowsRootFolder,
            allowingRootFileCreation: allowsRootFile)
    }

    static func checkStandardAddress(_ collection: WebDAVServer, username: String, provider: WebDAVProvider) throws {
        if provider == .pydioCells, !collection.isPydioCellsCollection { throw WebDAVFailure.invalidAddress }
        if provider.usesNamedWebDAV {
            let pCloudRegion = PCloudWebDAVRegion.allCases.first { $0.host == collection.displayName }
            if provider == .pCloud, pCloudRegion == nil { throw WebDAVFailure.differentServer }
            let kDriveID: String?
            if provider == .kDrive {
                let host = collection.displayName
                guard host.hasSuffix(Self.kDriveHostSuffix) else { throw WebDAVFailure.differentServer }
                let id = String(host.dropLast(Self.kDriveHostSuffix.count))
                guard (try? Self.kDriveServer(id: id)) == collection else { throw WebDAVFailure.differentServer }
                kDriveID = id
            } else { kDriveID = nil }
            guard try Self.namedWebDAVServer(for: provider, username: username, pCloudRegion: pCloudRegion,
                kDriveID: kDriveID) == collection else {
                throw WebDAVFailure.differentServer
            }
        }
    }

    public func connectSaved(_ provider: WebDAVProvider, from vault: WebDAVSavedConnections,
                             matching expected: WebDAVReconnectIdentity? = nil,
                             shortcut: WebDAVSavedConnections.SavedShortcut? = nil) async throws -> WebDAVFolderPage {
        guard provider.supportsSavedConnection else { throw WebDAVFailure.standardPrincipalUnavailable }
        return try await connect(provider: provider, listing: { [http] in
            let saved = try await vault.load(provider, matching: shortcut)
            if let expected, expected != .init(server: saved.server, provider: provider,
                                               account: saved.userID, personalSpace: saved.personalSpace) {
                throw WebDAVFailure.reconnectAccountChanged
            }
            let client = if provider.usesStandardDAV {
                try await WebDAVClient.connectStandard(to: saved.server, credential: saved.credential, observingAccount: true, http: http)
            } else if provider.usesPersonalSpace {
                try await WebDAVClient.connectPersonalSpace(on: saved.server, credential: saved.credential, provider: provider, http: http)
            } else {
                try await WebDAVClient.connect(to: saved.server, credential: saved.credential, http: http)
            }
            guard client.userID.utf8.elementsEqual(saved.userID.utf8), client.personalSpaceBinding == saved.personalSpace else {
                throw WebDAVFailure.savedAccountChanged
            }
            let observed = try await client.list([])
            try await client.checkStandardPrincipal()
            return .init(client: client, observed: observed, nickname: saved.nickname, readOnly: saved.readOnly,
                savedRootWriteID: saved.standardRootWriteID, requireSavedBinding: { try await vault.requireCurrent(saved, for: provider) })
        })
    }

    @discardableResult public func rememberConnection(in vault: WebDAVSavedConnections, nickname: String? = nil,
                                                       addingConnection: Bool = false)
        async throws -> WebDAVSavedConnections.SavedShortcut {
        guard let connection else { throw WebDAVFailure.changed }
        guard connection.project == nil else { throw WebDAVFailure.sessionNotSavable }
        guard connection.provider.supportsSavedConnection else { throw WebDAVFailure.standardPrincipalUnavailable }
        return try await run {
            let writeID: Data?
            if connection.standardRootFileCreation, let root = connection.standardRootFolder {
                guard try await connection.dav.standardRootFolderWitness() == root else { throw WebDAVFailure.changed }
                writeID = root.resourceID
            } else { writeID = nil }
            return try await vault.remember(connection.dav, for: connection.provider, nickname: nickname,
                readOnly: connection.serverChanges == .readOnly, addingConnection: addingConnection, standardRootWriteID: writeID)
        }
    }

    func checkReconnectInstallation(_ expected: WebDAVReconnectIdentity?, provider: WebDAVProvider,
                                            server: WebDAVServer) throws {
        if let expected, expected.isProjectSpace || expected.provider != provider || expected.server != server {
            throw WebDAVFailure.reconnectAccountChanged
        }
    }

    func connect(provider: WebDAVProvider, matching expected: WebDAVReconnectIdentity?, allowingRootFolderCreation: Bool = false,
                         allowingRootFileCreation: Bool = false,
                         opening: @escaping @Sendable () async throws -> WebDAVClient)
        async throws -> WebDAVFolderPage {
        try await connect(provider: provider, allowingRootFolderCreation: allowingRootFolderCreation,
            allowingRootFileCreation: allowingRootFileCreation, listing: {
            let client = try await opening()
            if let expected, expected != .init(server: client.server, provider: provider,
                                               account: client.userID, personalSpace: client.personalSpaceBinding) {
                throw WebDAVFailure.reconnectAccountChanged
            }
            let observed = try await client.list([])
            try await client.checkStandardPrincipal()
            return .init(client: client, observed: observed)
        })
    }

    func connect(provider: WebDAVProvider, project: PersonalSpaceProjectRoute? = nil, allowingRootFolderCreation: Bool = false,
                         allowingRootFileCreation: Bool = false,
                         listing: @escaping @Sendable () async throws -> ObservedConnection)
        async throws -> WebDAVFolderPage {
        guard connection == nil else { throw WebDAVFailure.changed }
        let readOnly = opensReadOnly
        let standardFolderActivity = provider == .standard && serverChanges == .qualifiedWrites && project == nil
        let (opened, standardRootFolder) = try await run {
            let opened = try await listing()
            let probeStandardRoot = standardFolderActivity && !readOnly && !opened.readOnly
                && (allowingRootFolderCreation || opened.savedRootWriteID != nil) && !opened.client.userID.isEmpty
            let observed: StandardWebDAVRootWitness? = if probeStandardRoot {
                try? await opened.client.standardRootFolderWitness()
            } else { nil }
            let root = observed.flatMap { value in
                opened.savedRootWriteID.map { value.resourceID == $0 } == false ? nil : value
            }
            try await opened.requireSavedBinding?()
            return (opened, root)
        }
        let client = opened.client
        let changes = readOnly || opened.readOnly || project != nil || provider.usesStandardDAV ? .readOnly : serverChanges
        let standardRootAccount = standardFolderActivity && !client.userID.isEmpty
            ? StandardWebDAVRootWitness.account(for: client.userID) : nil
        let connected = Connection(id: UUID(), provider: provider, dav: client,
            serverChanges: changes, project: project, standardRootAccount: standardRootAccount,
            standardRootFolder: standardRootFolder,
            standardRootFileCreation: (allowingRootFileCreation || opened.savedRootWriteID != nil) && standardRootFolder?.canBind == true)
        connection = connected
        let initial = connected.page(for: opened.observed, savedNickname: opened.nickname)
        page = initial
        return initial
    }

    public func list(_ folder: WebDAVFolderLocation) async throws -> WebDAVFolderPage {
        guard let connection, connection.id == folder.connectionID, connection.provider == folder.provider else {
            throw WebDAVFailure.changed
        }
        let expected: WebDAVResource?
        if connection.project != nil {
            expected = page?.folder == folder ? page?.observedFolder
                : page?.items.first(where: { $0.folder == folder })?.resource
        } else {
            expected = nil
        }
        let loaded = try await run {
            switch folder.section {
            case .files:
                if connection.project != nil {
                    guard let scope = connection.fileDownloadScope, WebDAVFolderIntent.supportsParent(folder.path) else {
                        throw WebDAVFailure.changed
                    }
                    let dav = connection.dav
                    try await dav.checkProjectDownloadScope(scope)
                    let listing = try await dav.list(folder.path)
                    guard scope.admitsFolder(listing.subject), expected?.matchesFolder(listing.subject) != false
                    else { throw WebDAVFailure.changed }
                    do {
                        _ = try await dav.checkedFolderTrail(to: listing.subject, scope: .unshared(scope))
                    } catch WebDAVFailure.folderDownloadUnavailable { throw WebDAVFailure.changed }
                    try await dav.checkProjectDownloadScope(scope)
                    return connection.page(for: listing)
                }
                let listing = try await connection.dav.list(folder.path)
                return connection.page(for: listing)
            case .favorites:
                guard connection.provider.usesClassicFileAPIs else { throw WebDAVFailure.changed }
                return connection.page(for: try await connection.dav.listFavorites(), collection: connection.favorites)
            case .trash: return try await connection.trashPage()
            case .search(let scope):
                let listing: WebDAVListing
                switch scope.filter {
                case .name(let query):
                    switch connection.provider {
                    case .ownCloudServer where folder.path.isEmpty:
                        listing = try await connection.dav.searchOwnCloudNames(query, id: scope.folderID, instanceID: scope.instanceID)
                    case .nextcloud:
                        listing = try await connection.dav.searchNextcloud(.filename(query), in: folder.path, id: scope.folderID, instanceID: scope.instanceID)
                    default: throw WebDAVFailure.searchUnavailable
                    }
                case .recentFiles:
                    guard connection.provider == .nextcloud else { throw WebDAVFailure.searchUnavailable }
                    listing = try await connection.dav.searchNextcloud(.recentFiles, in: folder.path, id: scope.folderID, instanceID: scope.instanceID)
                case .spaceName(let query):
                    let project = connection.project == nil ? nil : connection.fileDownloadScope
                    guard WebDAVClient.supportsSpaceNameSearch(on: connection.provider, project: connection.project != nil),
                          folder.path.isEmpty,
                          connection.project == nil || project != nil
                    else { throw WebDAVFailure.searchUnavailable }
                    listing = try await connection.dav.searchSpaceNames(query, on: connection.provider, id: scope.folderID,
                        instanceID: scope.instanceID, project: project)
                case .systemTag(let id, let name):
                    guard connection.provider == .nextcloud, folder.path.isEmpty else { throw WebDAVFailure.tagsUnavailable }
                    listing = try await connection.dav.taggedFiles(.init(id: id, name: name), id: scope.folderID, instanceID: scope.instanceID)
                }
                return connection.page(for: listing, collection: folder)
            }
        }
        guard loaded.folder == folder else { throw WebDAVFailure.changed }
        page = loaded
        return loaded
    }

    public func projectSpaces(from expected: WebDAVFolderPage) async throws -> PersonalSpaceProjectCatalog {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canBrowseProjectSpaces else { throw WebDAVFailure.projectSpacesUnavailable }
        let result = try await run { try await connection.dav.personalSpaceProjects(provider: connection.provider) }
        _ = try checkedFolderPage(expected)
        return .init(projects: result.routes.map { .init(id: UUID(), route: $0) }, isIncomplete: result.isIncomplete,
                     pageID: page.id, account: connection.reconnectIdentity)
    }

    public func openProjectSpace(_ id: UUID, from catalog: PersonalSpaceProjectCatalog, in expected: WebDAVFolderPage)
        async throws -> (session: WebDAVSession, page: WebDAVFolderPage) {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canBrowseProjectSpaces, catalog.pageID == page.id, catalog.account == connection.reconnectIdentity,
              let project = catalog.projects.first(where: { $0.id == id })?.route else { throw WebDAVFailure.changed }
        let source = connection.dav, provider = connection.provider
        let opened: (client: WebDAVClient, listing: WebDAVListing) = try await run {
            guard try await source.personalSpaceProjects(provider: provider).routes.contains(project) else { throw WebDAVFailure.changed }
            let client = WebDAVClient(server: source.server, credential: source.credential, userID: source.userID,
                                     http: source.http, personalSpaceRoot: project.path)
            let listing = try await client.list([])
            guard project.identifiesRoot(listing.subject), try await source.personalSpaceProjects(provider: provider).routes.contains(project) else {
                throw WebDAVFailure.changed
            }
            return (client, listing)
        }
        _ = try checkedFolderPage(expected)
        let child = WebDAVSession(http: http, serverChanges: .readOnly)
        do {
            let contents = try await child.connect(provider: provider, project: project,
                listing: { .init(client: opened.client, observed: opened.listing) })
            _ = try checkedFolderPage(expected)
            return (child, contents)
        } catch {
            await child.disconnect()
            throw error
        }
    }

    public func openFolderInNewTab(_ item: WebDAVItem, in expected: WebDAVFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws
        -> (session: WebDAVSession, page: WebDAVFolderPage, selectedID: UUID?) {
        let (connection, displayed) = try checkedFolderPage(expected)
        let dav = connection.dav, provider = connection.provider
        let search = displayed.searchResult(for: item.id)
        let opened: WebDAVListing
        if let former = displayed.classicFormerFolder(for: item.id) {
            opened = try await run {
                guard await current() else { throw WebDAVFailure.changed }
                try await former.recheck(using: dav)
                let ancestors = try await dav.folderCreationAncestors(of: former.path)
                let listing = try await dav.list(former.path)
                guard listing.subject.path == former.path, listing.subject.isIdentifiedUnsharedFolder, !listing.isIncomplete,
                      !ancestors.contains(where: { $0.instanceFileID == listing.subject.instanceFileID }) else {
                    throw WebDAVFailure.changed
                }
                try await former.recheck(using: dav)
                try await dav.recheckFolderCreationAncestors(ancestors)
                let confirmed = try await dav.inspect(former.path, collection: true)
                guard listing.subject.matchesFolder(confirmed), confirmed.isIdentifiedUnsharedFolder, await current() else {
                    throw WebDAVFailure.changed
                }
                return listing
            }
        } else if let former = displayed.personalFormerFolder(for: item.id) {
            guard let scope = connection.folderReadScope, let unshared = scope.unshared else { throw WebDAVFailure.changed }
            opened = try await run {
                guard await current() else { throw WebDAVFailure.changed }
                func checkTrash() async throws {
                    let report = try await dav.listSpaceTrash(on: provider)
                    guard !report.isIncomplete,
                          report.rows.filter({ $0.matchesListedEntry(former.entry) }).count == 1 else { throw WebDAVFailure.changed }
                }
                try await checkTrash()
                let listing = try await dav.list(former.path)
                guard listing.subject.path == former.path, unshared.admitsFolder(listing.subject), !listing.isIncomplete else {
                    throw WebDAVFailure.changed
                }
                let trail = try await dav.checkedFolderTrail(to: listing.subject, scope: scope)
                try await checkTrash()
                let confirmed = try await dav.checkedFolderTrail(to: listing.subject, scope: scope)
                guard trail.count == confirmed.count, zip(trail, confirmed).allSatisfy({ $0.matchesFolder($1) }), await current() else {
                    throw WebDAVFailure.changed
                }
                return listing
            }
        } else if let search {
            opened = try await listFolder(forSearchResult: search, in: displayed, using: connection, confirming: current)
        } else {
            guard let folder = displayed.separateFolder(for: item.id) else { throw WebDAVFailure.changed }
            opened = try await run {
                if provider.usesStandardDAV {
                    return try await dav.listCheckedStandardChild(folder.child, in: folder.parent, confirming: current)
                }
                if let scope = folder.scope {
                    guard await current() else { throw WebDAVFailure.changed }
                    do {
                        try await dav.checkProjectDownloadScope(scope)
                        let ancestors = try await dav.checkedFolderTrail(to: folder.parent, scope: .unshared(scope))
                        guard !ancestors.contains(where: { $0.fileID == folder.child.fileID }), await current() else { throw WebDAVFailure.changed }
                        let listing = try await dav.list(folder.child.path)
                        guard folder.child.matchesFolder(listing.subject), scope.admitsFolder(listing.subject), !listing.isIncomplete else {
                            throw WebDAVFailure.changed
                        }
                        let verified = try await dav.checkedFolderTrail(to: folder.child, scope: .unshared(scope))
                        guard verified.count == ancestors.count + 1, zip(ancestors, verified).allSatisfy({ $0.matchesFolder($1) })
                        else { throw WebDAVFailure.changed }
                        try await dav.checkProjectDownloadScope(scope)
                        guard await current() else { throw WebDAVFailure.changed }
                        return listing
                    } catch WebDAVFailure.folderDownloadUnavailable { throw WebDAVFailure.changed }
                }
                guard await current(), folder.parent.matchesFolder(try await dav.inspect(folder.parent.path, collection: true))
                else { throw WebDAVFailure.changed }
                let contents = try await dav.list(folder.child.path)
                guard folder.child.matchesFolder(contents.subject),
                      folder.parent.matchesFolder(try await dav.inspect(folder.parent.path, collection: true)),
                      folder.child.matchesFolder(try await dav.inspect(folder.child.path, collection: true)),
                      await current() else { throw WebDAVFailure.changed }
                return contents
            }
        }
        _ = try checkedFolderPage(expected)
        let child = WebDAVSession(http: http, serverChanges: displayed.opensFolderTabReadOnly ? .readOnly : connection.serverChanges,
                                  originalSaveProvider: originalSaveProvider)
        do {
            let contents = try await child.connect(provider: provider, project: connection.project,
                listing: { .init(client: dav, observed: opened) })
            guard await current() else { throw WebDAVFailure.changed }
            _ = try checkedFolderPage(expected)
            let selected = try search.flatMap { try contents.selection(forSearchResult: $0) }
            return (child, contents, selected)
        } catch {
            await child.disconnect()
            throw error
        }
    }

    public func openCurrentFolderInNewTab(from expected: WebDAVFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> (session: WebDAVSession, page: WebDAVFolderPage) {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canOpenCurrentFolderInNewTab, let subject = displayed.observedFolder else { throw WebDAVFailure.changed }
        let dav = connection.dav, provider = connection.provider
        let opened = try await run {
            func checkRoute() async throws -> [WebDAVResource] {
                guard await current() else { throw WebDAVFailure.changed }
                if provider.usesStandardDAV {
                    try await dav.checkStandardPrincipal()
                    return try await dav.checkedFolderTrail(to: subject, scope: .standard)
                }
                if connection.project != nil {
                    guard let scope = connection.fileDownloadScope else { throw WebDAVFailure.changed }
                    try await dav.checkProjectDownloadScope(scope)
                    return try await dav.checkedFolderTrail(to: subject, scope: .unshared(scope))
                }
                return [try await dav.inspect(subject.path, collection: true)]
            }
            let before = try await checkRoute()
            guard let leaf = before.last, displayed.matchesCurrentCollection(subject, leaf), await current()
            else { throw WebDAVFailure.changed }
            let contents = try await dav.list(subject.path)
            guard !contents.isIncomplete, displayed.matchesCurrentCollection(subject, contents.subject) else { throw WebDAVFailure.changed }
            let after = try await checkRoute()
            guard after.count == before.count, zip(before, after).allSatisfy({ displayed.matchesCurrentCollection($0, $1) }),
                  await current() else { throw WebDAVFailure.changed }
            return contents
        }
        _ = try checkedFolderPage(expected)
        let child = WebDAVSession(http: http, serverChanges: connection.serverChanges, originalSaveProvider: originalSaveProvider)
        do {
            let contents = try await child.connect(provider: provider, project: connection.project,
                listing: { .init(client: dav, observed: opened, nickname: displayed.savedNickname) })
            guard displayed.permitsCurrentFolderTab(contents), await current() else { throw WebDAVFailure.changed }
            _ = try checkedFolderPage(expected)
            return (child, contents)
        } catch {
            await child.disconnect()
            throw error
        }
    }

    public func showFavorites(from expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider.usesClassicFileAPIs, page.folder.isFiles else { throw WebDAVFailure.changed }
        return try await list(connection.favorites)
    }

    public func incomingClassicShares(in expected: WebDAVFolderPage) async throws -> ClassicIncomingShares {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canBrowseClassicIncomingShares else { throw WebDAVFailure.sharingUnavailable }
        let report = try await run { try await connection.dav.classicIncomingShares(on: displayed.id, provider: connection.provider) }
        _ = try checkedFolderPage(expected)
        return report
    }

    public func openIncomingClassicShare(_ id: UUID, in report: ClassicIncomingShares, from expected: WebDAVFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws
        -> (session: WebDAVSession, page: WebDAVFolderPage, selectedID: UUID?) {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canBrowseClassicIncomingShares, displayed.id == report.page, report.provider == connection.provider,
              let share = report.items.first(where: { $0.id == id }) else { throw WebDAVFailure.changed }
        let opened = try await run { try await connection.dav.listClassicIncomingMount(share.binding, confirming: current) }
        _ = try checkedFolderPage(expected)
        let child = WebDAVSession(http: http, serverChanges: .readOnly)
        do {
            let contents = try await child.connect(provider: connection.provider,
                listing: { .init(client: connection.dav, observed: opened.listing) })
            let selection = try contents.selection(forSearchResult: opened.member)
            guard await current() else { throw WebDAVFailure.changed }
            _ = try checkedFolderPage(expected)
            guard displayed.permitsIncomingShareTab(contents, for: share, selecting: selection) else { throw WebDAVFailure.changed }
            return (child, contents, selection)
        } catch {
            await child.disconnect()
            throw error
        }
    }

    public func incomingOpenCloudShares(in expected: WebDAVFolderPage) async throws -> OpenCloudIncomingShares {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canBrowseOpenCloudIncomingShares else { throw WebDAVFailure.sharingUnavailable }
        let report = try await run { try await connection.dav.openCloudIncomingShares() }
        _ = try checkedFolderPage(expected)
        return .init(items: report.items, isIncomplete: report.isIncomplete, pageID: displayed.id,
            account: connection.reconnectIdentity)
    }

    public func openCloudShareBrowserAddress(_ id: UUID, in report: OpenCloudIncomingShares, from expected: WebDAVFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> URL {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canBrowseOpenCloudIncomingShares, displayed.id == report.pageID, report.account == connection.reconnectIdentity,
              let binding = report.items.first(where: { $0.id == id })?.binding else { throw WebDAVFailure.changed }
        let address = try await run { try await connection.dav.openCloudIncomingShareAddress(binding, confirming: current) }
        guard await current() else { throw WebDAVFailure.changed }
        _ = try checkedFolderPage(expected)
        return address
    }

    public func showTrash(from expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canBrowseTrash else { throw WebDAVFailure.trashUnavailable }
        return try await list(connection.trash)
    }

    public func restoreOwnCloudTrashFile(_ item: WebDAVItem, in expected: WebDAVFolderPage,
        history: OwnCloudTrashRestoreHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> OwnCloudTrashRestoreOutcome {
        let (connection, visible) = try checkedFolderPage(expected)
        guard connection.provider == .ownCloudServer, let source = visible.ownCloudRestoreSource(for: item) else {
            throw WebDAVFailure.trashUnavailable
        }
        let account = try WebDAVFolderIntent.accountBinding(connection.dav, provider: .ownCloudServer)
        return try await run(deliveringSettlement: true) {
            try await OwnCloudTrashRestoreWork.restore(source, using: connection.dav, account: account, history: history, confirming: current)
        }
    }

    public func observeOwnCloudTrashRestore(_ item: WebDAVItem, in expected: WebDAVFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OwnCloudTrashRestoreOffer {
        let (connection, visible) = try checkedFolderPage(expected)
        guard visible.canRestoreOwnCloudTrashFileWithDifferentName(item), let source = visible.ownCloudRestoreSource(for: item)
        else { throw WebDAVFailure.trashUnavailable }
        let account = try WebDAVFolderIntent.accountBinding(connection.dav, provider: .ownCloudServer)
        let offer = try await run {
            try await OwnCloudTrashRestoreWork.observe(source, pageID: visible.id, using: connection.dav,
                account: account, confirming: current)
        }
        _ = try checkedFolderPage(expected)
        return offer
    }

    public func restoreOwnCloudTrashFile(_ item: WebDAVItem, named name: String, using offer: OwnCloudTrashRestoreOffer,
        in expected: WebDAVFolderPage, history: OwnCloudTrashRestoreHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OwnCloudTrashRestoreOutcome {
        let (connection, visible) = try checkedFolderPage(expected)
        guard visible.canRestoreOwnCloudTrashFileWithDifferentName(item), let source = visible.ownCloudRestoreSource(for: item)
        else { throw WebDAVFailure.trashUnavailable }
        let account = try WebDAVFolderIntent.accountBinding(connection.dav, provider: .ownCloudServer)
        guard offer.account == account, offer.pageID == visible.id, offer.source == source else { throw WebDAVFailure.changed }
        guard Self.acceptsUnusedSiblingName(name, differingFrom: source.name) else { throw FileOperationFailure.invalidRequest }
        return try await run(deliveringSettlement: true) {
            try await OwnCloudTrashRestoreWork.restore(source, using: connection.dav, account: account,
                history: history, alternate: (name, offer), confirming: current)
        }
    }

    public func pendingOwnCloudTrashRestores(in expected: WebDAVFolderPage, history: OwnCloudTrashRestoreHistory)
        async throws -> [OwnCloudTrashRestoreReview] {
        let (connection, visible) = try checkedFolderPage(expected)
        guard visible.canReviewOwnCloudRestores else { throw WebDAVFailure.trashUnavailable }
        let account = try WebDAVFolderIntent.accountBinding(connection.dav, provider: .ownCloudServer)
        let records = try await history.pending(account: account)
        _ = try checkedFolderPage(expected)
        return records
    }

    public func checkOwnCloudTrashRestore(_ review: OwnCloudTrashRestoreReview, in expected: WebDAVFolderPage,
        history: OwnCloudTrashRestoreHistory) async throws -> OwnCloudTrashRestoreState {
        let client = try checkedOwnCloudTrashRestore(review, in: expected)
        let state = try await run {
            let reservation = try await history.reserve(review)
            defer { withExtendedLifetime(reservation) {} }
            return try await OwnCloudTrashRestoreWork.proof(review.intent, using: client).state
        }
        _ = try checkedOwnCloudTrashRestore(review, in: expected)
        return state
    }

    public func forgetOwnCloudTrashRestore(_ review: OwnCloudTrashRestoreReview, in expected: WebDAVFolderPage,
        history: OwnCloudTrashRestoreHistory) async throws {
        _ = try checkedOwnCloudTrashRestore(review, in: expected)
        let reservation = try await history.reserve(review)
        _ = try checkedOwnCloudTrashRestore(review, in: expected)
        try await history.retire(reservation)
    }

    func checkedOwnCloudTrashRestore(_ review: OwnCloudTrashRestoreReview, in expected: WebDAVFolderPage) throws -> WebDAVClient {
        let (connection, visible) = try checkedFolderPage(expected)
        guard visible.canReviewOwnCloudRestores, connection.provider == .ownCloudServer,
              try WebDAVFolderIntent.accountBinding(connection.dav, provider: .ownCloudServer) == review.intent.account else {
            throw WebDAVFailure.changed
        }
        return connection.dav
    }

    public func searchNames(_ text: String, from expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canSearchNames || page.canSearchOwnCloudNames, let query = WebDAVClient.filenameQuery(text),
              let folderID = page.observedFolder?.fileID, let instanceID = page.observedFolder?.instanceFileID else {
            throw WebDAVFailure.searchUnavailable
        }
        let scope = WebDAVFolderLocation.SearchScope(filter: .name(query), folderID: folderID, instanceID: instanceID)
        return try await list(.init(connectionID: connection.id, provider: connection.provider,
            path: page.folder.path, name: "Search Results", section: .search(scope)))
    }

    public func showRecentFiles(from expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canSearchNames, let folderID = page.observedFolder?.fileID, let instanceID = page.observedFolder?.instanceFileID
        else { throw WebDAVFailure.searchUnavailable }
        let scope = WebDAVFolderLocation.SearchScope(filter: .recentFiles, folderID: folderID, instanceID: instanceID)
        return try await list(.init(connectionID: connection.id, provider: .nextcloud,
            path: page.folder.path, name: "Recently Modified", section: .search(scope)))
    }

    public func searchSpaceNames(_ text: String, from expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canSearchSpaceNames, let query = WebDAVClient.spaceFilenameQuery(text),
              let id = page.observedFolder?.spaceBrowserFileID else { throw WebDAVFailure.searchUnavailable }
        let scope = WebDAVFolderLocation.SearchScope(filter: .spaceName(query), folderID: id, instanceID: id)
        return try await list(.init(connectionID: connection.id, provider: connection.provider,
            path: [], name: "Search Results", section: .search(scope)))
    }

    public func assignedTags(in expected: WebDAVFolderPage) async throws -> NextcloudTagCatalog {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canBrowseTags, let folderID = page.observedFolder?.fileID, let instanceID = page.observedFolder?.instanceFileID
        else { throw WebDAVFailure.tagsUnavailable }
        let report = try await run {
            let client = connection.dav
            _ = try await client.inspectSearchFolder([], id: folderID, instanceID: instanceID)
            let report = try await client.assignedTags()
            _ = try await client.inspectSearchFolder([], id: folderID, instanceID: instanceID)
            return report
        }
        _ = try checkedFolderPage(expected)
        return .init(tags: report.tags.map { .init(id: UUID(), tag: $0) }, isIncomplete: report.isIncomplete, page: page.id)
    }

    public func inspectEditableTags(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> NextcloudFileTagReview {
        let (connection, page) = try checkedFolderPage(expected)
        guard let subject = page.tagResources(for: item.id) else { throw WebDAVFailure.tagsUnavailable }
        tagOffer = nil
        let rows = try await run { try await connection.dav.editableTags(on: subject.file, in: subject.parent) }
        _ = try checkedFolderPage(expected)
        let offer = UUID()
        tagOffer = offer
        return .init(fileName: subject.file.name,
            tags: rows.map { .init(id: UUID(), isAssigned: $0.assigned, tag: $0.0) }, offer: offer, page: page.id, item: item.id)
    }

    public func changeTag(_ entry: UUID, from review: NextcloudFileTagReview, in expected: WebDAVFolderPage,
                          confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> NextcloudTagChangeOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        guard review.page == page.id, tagOffer == review.offer, let subject = page.tagResources(for: review.item),
              let choice = review.tags.first(where: { $0.id == entry }) else { throw WebDAVFailure.changed }
        tagOffer = nil
        return try await run(deliveringSettlement: true) {
            try await connection.dav.changeTag(choice.tag, assigned: choice.isAssigned, on: subject.file, in: subject.parent, confirming: current)
        }
    }

    public func showTaggedFiles(_ id: UUID, from catalog: NextcloudTagCatalog, in expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canBrowseTags, catalog.page == page.id, let tag = catalog.tags.first(where: { $0.id == id })?.tag,
              let folderID = page.observedFolder?.fileID, let instanceID = page.observedFolder?.instanceFileID
        else { throw WebDAVFailure.changed }
        let scope = WebDAVFolderLocation.SearchScope(filter: .systemTag(id: tag.id, name: tag.name), folderID: folderID, instanceID: instanceID)
        return try await list(.init(connectionID: connection.id, provider: .nextcloud, path: [], name: tag.name, section: .search(scope)))
    }

    public func openTaggedLocation(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> (page: WebDAVFolderPage, file: UUID?) {
        guard expected.folder.isTagSearch else { throw WebDAVFailure.changed }
        return try await openClassicSearchLocation(for: item, in: expected)
    }

    public func openClassicSearchLocation(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> (page: WebDAVFolderPage, file: UUID?) {
        let (connection, page) = try checkedFolderPage(expected)
        guard (connection.provider == .nextcloud && (page.folder.isTagSearch || page.folder.isRecentFiles) || page.folder.isOwnCloudNameSearch),
              let resource = page.searchResult(for: item.id) else { throw WebDAVFailure.changed }
        let listing = try await listFolder(forSearchResult: resource, in: page, using: connection, confirming: { true })
        _ = try checkedFolderPage(expected)
        let result = connection.page(for: listing)
        let selection = try result.selection(forSearchResult: resource)
        self.page = result
        return (result, selection)
    }

    public func openSpaceSearchLocation(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> (page: WebDAVFolderPage, file: UUID?) {
        let (connection, page) = try checkedFolderPage(expected)
        guard WebDAVClient.supportsSpaceNameSearch(on: connection.provider, project: connection.project != nil),
              page.folder.isSpaceNameSearch,
              let resource = page.items.first(where: { $0.id == item.id })?.resource, let id = resource.fileID,
              !resource.path.isEmpty else { throw WebDAVFailure.changed }
        let listing = try await listFolder(forSearchResult: resource, in: page, using: connection, confirming: { true })
        _ = try checkedFolderPage(expected)
        guard connection.dav.matchesSpaceResource(listing.subject) else { throw WebDAVFailure.changed }
        let result = connection.page(for: listing)
        let selected: UUID?
        if resource.isFolder {
            guard listing.subject.path == resource.path, listing.subject.spaceBrowserFileID == id else { throw WebDAVFailure.changed }
            selected = nil
        } else {
            guard resource.path.dropLast().elementsEqual(listing.subject.path), let current = result.items.first(where: {
                guard let file = $0.resource, file.path == resource.path, !file.isFolder, file.spaceBrowserFileID == id else { return false }
                return connection.project == nil || connection.fileDownloadScope?.admitsFile(file) == true
            }) else { throw WebDAVFailure.changed }
            selected = current.id
        }
        self.page = result
        return (result, selected)
    }

    func listFolder(forSearchResult resource: WebDAVResource, in page: WebDAVFolderPage, using connection: Connection,
                            confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVListing {
        let path = resource.isFolder ? resource.path : Array(resource.path.dropLast())
        return try await run {
            guard await current() else { throw WebDAVFailure.changed }
            try await connection.checkSearchScope(page.folder)
            let listing = try await connection.dav.list(path)
            if connection.project != nil {
                guard let proof = connection.fileDownloadScope, proof.admitsFolder(listing.subject) else { throw WebDAVFailure.changed }
                _ = try await connection.dav.checkedFolderTrail(to: listing.subject, scope: .unshared(proof))
            }
            if page.folder.isOwnCloudNameSearch {
                let scope = WebDAVUnsharedExport.ownCloudServer
                guard scope.admitsFolder(listing.subject), !listing.isIncomplete else { throw WebDAVFailure.changed }
                _ = try await connection.dav.checkedFolderTrail(to: listing.subject, scope: .unshared(scope))
                if !resource.isFolder {
                    guard let file = listing.children.first(where: { $0.path == resource.path && !$0.isFolder }),
                          scope.admitsFile(file), file.fileID == resource.fileID, file.instanceFileID == resource.instanceFileID
                    else { throw WebDAVFailure.changed }
                }
            }
            try await connection.checkSearchScope(page.folder)
            guard await current() else { throw WebDAVFailure.changed }
            return listing
        }
    }

    public func setFavorite(_ enabled: Bool, on item: WebDAVItem, in expected: WebDAVFolderPage,
                            confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> WebDAVFavoriteOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        guard let row = page.favoriteResource(for: item) else { throw WebDAVFailure.changed }
        return try await run(deliveringSettlement: true) {
            try await connection.dav.setFavorite(enabled, on: row, confirming: current)
        }
    }

    public func nextcloudBrowserAddress(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> URL {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, !displayed.folder.isTrash, !displayed.folder.isMetadataSearch,
              let target = displayed.items.first(where: { $0.id == item.id })?.resource else { throw WebDAVFailure.changed }
        let address = try await run {
            try await connection.checkSearchScope(displayed.folder)
            let address = try await connection.dav.nextcloudBrowserAddress(for: target, requiringFavorite: displayed.folder.isFavorites)
            try await connection.checkSearchScope(displayed.folder)
            return address
        }
        _ = try checkedFolderPage(expected)
        return address
    }

    public func nextcloudFolderAddress(in expected: WebDAVFolderPage) async throws -> URL {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canOpenFolderInNextcloud, let target = displayed.observedFolder,
              target.isFolder, target.path == displayed.folder.path else { throw WebDAVFailure.changed }
        let address = try await run {
            try await connection.dav.nextcloudBrowserAddress(for: target, requiringFavorite: false)
        }
        _ = try checkedFolderPage(expected)
        return address
    }

    public func nextcloudTrashAddress(highlighting item: WebDAVItem? = nil, in expected: WebDAVFolderPage) async throws -> URL {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canOpenNextcloudTrashInBrowser else { throw WebDAVFailure.changed }
        let target = item.flatMap(displayed.nextcloudTrashLinkTarget(for:))
        guard item == nil || target != nil else { throw WebDAVFailure.changed }
        let address = try await run { try await connection.dav.nextcloudTrashBrowserAddress(highlighting: target) }
        _ = try checkedFolderPage(expected)
        return address
    }

    public func personalSpaceBrowserAddress(for item: WebDAVItem?, in expected: WebDAVFolderPage) async throws -> URL {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard let target = displayed.personalSpaceLinkResources(for: item) else { throw WebDAVFailure.changed }
        let project = connection.project == nil ? nil : connection.fileDownloadScope
        guard connection.project == nil || project != nil && project == displayed.personalFolderScope else { throw WebDAVFailure.changed }
        let address = try await run {
            try await connection.dav.personalSpaceBrowserAddress(for: target.item, in: target.parent,
                provider: connection.provider, project: project)
        }
        _ = try checkedFolderPage(expected)
        return address
    }

    /// Validate a row against the page that currently owns it before opening
    /// its child folder. Back and Forward use their previously checked routes.
    public func openFolder(_ item: WebDAVItem, from expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard !page.folder.isMetadataSearch, let row = page.items.first(where: { $0.id == item.id }), let resource = row.resource,
              let folder = row.folder else { throw WebDAVFailure.changed }
        if page.folder.isFiles { return try await list(folder) }
        let listing = try await run {
            try await connection.checkSearchScope(page.folder)
            let listed = try await connection.dav.list(folder.path)
            guard resource.matchesFolder(listed.subject), !page.folder.isFavorites || listed.subject.isFavorite == true else {
                throw WebDAVFailure.changed
            }
            try await connection.checkSearchScope(page.folder)
            return listed
        }
        let loaded = connection.page(for: listing)
        self.page = loaded
        return loaded
    }


    func checkedItem(_ item: WebDAVItem, in expected: WebDAVFolderPage) throws -> (Connection, WebDAVItem, WebDAVResource) {
        try Task.checkCancellation()
        guard let connection, connection.id == expected.folder.connectionID,
              let page, page.id == expected.id, !page.folder.isMetadataSearch, let row = page.items.first(where: { $0.id == item.id }),
              let resource = row.resource, !resource.isFolder else {
            throw WebDAVFailure.changed
        }
        return (connection, row, resource)
    }

    public func disconnect() async {
        let stopping = slot.invalidate()
        connection = nil
        page = nil
        tagOffer = nil
        await stopping?.drain()
        slot.finishDrain(stopping)
    }

    func run<Value: Sendable>(deliveringSettlement: Bool = false, discarding discard: (@Sendable (Value) async -> Void)? = nil,
                                     _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let lease = try slot.start(busyError: WebDAVFailure.busy, work)
        defer { slot.finish(id: lease.id) }
        let result = try await ProviderSessionSlot.awaitTask(lease.task, deliveringSettlement: deliveringSettlement)
        do {
            guard slot.generation == lease.expectedGeneration else { throw WebDAVFailure.changed }
            return result
        } catch {
            await discard?(result)
            throw error
        }
    }
}
