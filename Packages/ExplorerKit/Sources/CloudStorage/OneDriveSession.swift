import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
import Foundation


@_spi(ApplicationOwnership)
public actor OneDriveSession {
    public static let maximumTextBytes = 64 << 10
    public static let maximumVersionRestoreBytes = 4 << 20
    static let stagedDownloadSizes = (CloudDownloadProducer.maximumBufferedBytes + 1)...(256 << 20)
    public static func acceptsName(_ name: String) -> Bool { OneDrivePublicationIntent.validName(name) }
    public static func acceptsNameSearch(_ name: String) -> Bool { OneDriveGraph.filenameQuery(name) != nil }
    public static func acceptsRename(_ name: String, from original: String) -> Bool {
        acceptsName(name) && acceptsName(original) && !OneDrivePublicationIntent.matches(name, original)
    }

    private let send: OneDriveGraph.Transport
    private let receive: OneDriveGraph.Stream
    private var slot = ProviderSessionSlot()
    private var connection: (id: UUID, graph: OneDriveGraph)?
    private var page: OneDrivePage?
    private var unsavedSignIn: (clientID: String, grant: OneDriveSavedGrant)?
    private var tokenCoordinator: CloudOAuthTokenCoordinator?
    private var automaticRefreshEnabled = true

    public func setAutomaticRefreshEnabled(_ enabled: Bool) {
        automaticRefreshEnabled = enabled
    }

    private init(send: @escaping OneDriveGraph.Transport, receive: @escaping OneDriveGraph.Stream,
                 graph: OneDriveGraph, page: OneDrivePage) {
        self.send = send
        self.receive = receive
        connection = (page.folder.connectionID, graph)
        self.page = page
    }

    public init() {
        let transport = BoundedProviderHTTPS()
        let streaming = BoundedProviderHTTPS(resourceTimeout: 300)
        receive = { request, length, verify, consume in
            guard let url = request.url, OneDriveGraph.isConsumerContentURL(url), request.httpMethod == "GET", request.httpBody == nil,
                  request.value(forHTTPHeaderField: "Authorization") == nil, request.value(forHTTPHeaderField: "Cookie") == nil,
                  request.value(forHTTPHeaderField: "Range") == nil else { throw OneDriveFailure.invalidConfiguration }
            do {
                try await streaming.receive(request, exactly: length, chunkBytes: ProviderTransferSpool.chunkBytes,
                    headers: ["Content-Encoding", "Content-Range", "Content-Length"], verify: verify, consume: consume)
            } catch let failure as BoundedProviderHTTPS.Failure { throw OneDriveGraph.transportFailure(failure) }
        }
        send = { request, limit in
            guard let url = request.url else { throw OneDriveFailure.invalidConfiguration }
            let statuses: Set<Int>
            let headers: [String]
            if url == OneDriveConsent.tokenEndpoint, request.httpMethod == "POST" {
                statuses = [200]
                headers = []
            } else if OneDriveGraph.isGraphURL(url), request.httpMethod == "GET", request.httpBody == nil {
                statuses = url.path.hasSuffix("/content") ? [] : [200, 400, 403, 404]
                headers = ["Location"]
            } else if OneDriveGraph.isCreateFolderURL(url), request.httpMethod == "POST",
                      let body = request.httpBody, (1...4_096).contains(body.count) {
                statuses = [201, 409]
                headers = []
            } else if OneDriveGraph.isNewUploadSessionURL(url), request.httpMethod == "POST",
                      let body = request.httpBody, (1...4_096).contains(body.count) {
                statuses = [200, 400, 409, 412, 423]
                headers = []
            } else if OneDriveGraph.isCreateEmptyTextRequest(request) {
                statuses = [200, 201, 400, 409, 412, 423]
                headers = []
            } else if OneDriveGraph.isRenameRequest(request) || OneDriveGraph.isMoveRequest(request) {
                statuses = [200, 409]
                headers = []
            } else if OneDriveGraph.isTrashRequest(request) || OneDriveGraph.isVersionRestoreRequest(request) {
                statuses = [204]
                headers = []
            } else if OneDriveGraph.isCancelUploadSessionRequest(request) {
                statuses = [200, 204, 404]
                headers = []
            } else if let uploadStatuses = OneDriveGraph.uploadStatuses(for: request) {
                statuses = uploadStatuses
                headers = []
            } else if OneDriveGraph.isConsumerContentURL(url), request.httpMethod == "GET", request.httpBody == nil,
                      request.value(forHTTPHeaderField: "Authorization") == nil, request.value(forHTTPHeaderField: "Cookie") == nil {
                statuses = [200]
                headers = ["Content-Encoding", "Content-Range"]
            } else { throw OneDriveFailure.invalidConfiguration }
            let isUploadPayload = OneDriveGraph.uploadStatuses(for: request) != nil
            do {
                let client = isUploadPayload ? streaming : transport
                return try await client.send(request, reading: statuses, limit: limit, headers: headers)
            } catch let failure as BoundedProviderHTTPS.Failure {
                throw OneDriveGraph.transportFailure(failure)
            }
        }
    }

    #if DEBUG
    @_spi(Qualification)
    public init(generatedRequest: @escaping @Sendable (URLRequest, Int) async throws -> (Int, Data, [String: String])) {
        let generated: OneDriveGraph.Transport = { request, limit in
            let (status, body, headers) = try await generatedRequest(request, limit)
            return .init(status: status, headers: headers, body: body)
        }
        send = generated
        receive = { request, length, verify, consume in
            let reply = try await generated(request, length)
            try verify(reply)
            guard reply.body.count == length else { throw OneDriveFailure.unexpectedReply }
            for offset in stride(from: 0, to: length, by: ProviderTransferSpool.chunkBytes) {
                try Task.checkCancellation()
                let start = reply.body.startIndex + offset
                let end = min(start + ProviderTransferSpool.chunkBytes, reply.body.endIndex)
                try await consume(reply.body[start..<end], offset)
            }
        }
    }
    #endif

    public func connect(_ consent: OneDriveConsent, callback: URL, matching expected: OneDriveReconnectIdentity? = nil,
                        nickname: String? = nil) async throws -> OneDrivePage {
        guard connection == nil else { throw OneDriveFailure.changed }
        let tokenRequest = try consent.tokenRequest(for: callback)
        let root = OneDriveFolderLocation(connectionID: UUID(), segments: [])
        let (graph, listed, refresh) = try await run { [send] in
            let (graph, refresh) = try await OneDriveGraph.connect(tokenRequest: tokenRequest, allowsChanges: consent.allowsChanges,
                remembersSignIn: consent.remembersSignIn, send: send)
            guard expected.map({ $0.account == graph.account }) ?? true else { throw OneDriveFailure.reconnectAccountChanged }
            var listed = try await graph.list(root)
            listed.connectionNickname = ConnectionNickname.normalized(nickname)
            return (graph, listed, refresh)
        }
        try Task.checkCancellation()
        if let refresh {
            let grant = OneDriveSavedGrant(account: graph.account, refreshToken: refresh,
                allowsChanges: consent.allowsChanges, nickname: listed.connectionNickname)
            unsavedSignIn = (consent.clientID, grant)
            tokenCoordinator = makeTokenCoordinator(graph: graph, grant: grant, clientID: consent.clientID, vault: nil, shortcut: nil)
        }
        connection = (root.connectionID, graph)
        page = listed
        return listed
    }

    @discardableResult public func rememberSignIn(in vault: OneDriveSavedSignIn, addingConnection: Bool = false)
        async throws -> OneDriveSavedSignIn.SavedShortcut {
        guard !slot.isBusy, let signIn = unsavedSignIn, signIn.clientID == vault.clientID,
              connection?.graph.account == signIn.grant.account else { throw OneDriveFailure.savedSignInUnavailable }
        unsavedSignIn = nil
        return try await run { try await vault.remember(signIn.grant, addingConnection: addingConnection) }
    }

    public func connectSaved(from vault: OneDriveSavedSignIn, matching expected: OneDriveReconnectIdentity? = nil,
                             shortcut: OneDriveSavedSignIn.SavedShortcut? = nil, nickname: String? = nil) async throws -> OneDrivePage {
        guard connection == nil else { throw OneDriveFailure.changed }
        let root = OneDriveFolderLocation(connectionID: UUID(), segments: [])
        let (graph, listed, rotatedGrant, savedShortcut) = try await run { [send] in
            let saved = try await vault.load(matching: shortcut)
            let grant = saved.grant
            guard expected.map({ $0.account == grant.account }) ?? true else { throw OneDriveFailure.reconnectAccountChanged }
            let request = grant.refreshRequest(clientID: vault.clientID)
            let (graph, refresh) = try await OneDriveGraph.connect(tokenRequest: request, allowsChanges: grant.allowsChanges,
                remembersSignIn: true, send: send)
            guard graph.account == grant.account, let refresh else { throw OneDriveFailure.savedAccountChanged }
            var listed = try await graph.list(root)
            listed.connectionNickname = ConnectionNickname.normalized(nickname) ?? grant.nickname
            try Task.checkCancellation()
            try await vault.rotate(saved, to: refresh, nickname: listed.connectionNickname)
            let updatedGrant = OneDriveSavedGrant(account: grant.account, refreshToken: refresh,
                allowsChanges: grant.allowsChanges, nickname: listed.connectionNickname)
            return (graph, listed, updatedGrant, shortcut)
        }
        try Task.checkCancellation()
        tokenCoordinator = makeTokenCoordinator(graph: graph, grant: rotatedGrant, clientID: vault.clientID,
            vault: vault, shortcut: savedShortcut)
        connection = (root.connectionID, graph)
        page = listed
        return listed
    }

    public func matchesSavedAccount(_ shortcut: OneDriveSavedSignIn.SavedShortcut, in vault: OneDriveSavedSignIn) async throws -> Bool {
        guard let connection else { return false }
        return try await run {
            let stored = try await vault.load(matching: shortcut)
            try Task.checkCancellation()
            return stored.grant.account == connection.graph.account && stored.grant.allowsChanges == connection.graph.allowsChanges
        }
    }

    public func list(_ folder: OneDriveFolderLocation) async throws -> OneDrivePage {
        try await ensureFreshConnection()
        guard let connection, connection.id == folder.connectionID else { throw OneDriveFailure.changed }
        let result = try await run {
            if let query = folder.nameSearch {
                let scope = OneDriveFolderLocation(connectionID: folder.connectionID, segments: folder.segments)
                return try await connection.graph.findNames(query, beneath: scope)
            }
            return try await connection.graph.list(folder)
        }
        page = result
        return result
    }

    private func makeTokenCoordinator(
        graph: OneDriveGraph,
        grant: OneDriveSavedGrant,
        clientID: String,
        vault: OneDriveSavedSignIn?,
        shortcut: OneDriveSavedSignIn.SavedShortcut?
    ) -> CloudOAuthTokenCoordinator {
        let send = self.send
        let persist: (@Sendable (String) async throws -> Void)? = if let vault {
            { @Sendable rotated in
                if let saved = try? await vault.load(matching: shortcut), saved.grant.account == grant.account {
                    _ = try? await vault.rotate(saved, to: rotated, nickname: grant.nickname)
                }
            }
        } else { nil }
        return CloudOAuthTokenCoordinator(
            initial: CloudOAuthAccessToken(accessToken: graph.bearer, expiresAt: graph.expires, refreshToken: grant.refreshToken),
            expiredError: OneDriveFailure.disconnected,
            refresh: { refreshToken in
                let activeGrant = OneDriveSavedGrant(account: grant.account, refreshToken: refreshToken,
                    allowsChanges: grant.allowsChanges, nickname: grant.nickname)
                return try await OneDriveGraph.refreshAccessToken(grant: activeGrant, clientID: clientID, send: send)
            },
            persistRefreshToken: persist
        )
    }

    /// Proactively refreshes an expiring or expired OAuth access token when a
    /// refresh token is available and automatic refresh is enabled.
    func ensureFreshConnection(forcingRefresh: Bool = false) async throws {
        guard automaticRefreshEnabled, let coordinator = tokenCoordinator, let active = connection else { return }
        let expectedGeneration = slot.generation
        let fresh = try await coordinator.validToken(forcingRefresh: forcingRefresh)
        guard slot.generation == expectedGeneration, let current = connection, current.id == active.id else { return }
        if fresh.accessToken != current.graph.bearer || fresh.expiresAt != current.graph.expires {
            connection = (current.id, current.graph.updatingToken(bearer: fresh.accessToken, expires: fresh.expiresAt))
        }
    }

    public func openFolder(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> OneDrivePage {
        guard let page, page.id == expected.id, let folder = page.items.first(where: { $0.id == item.id })?.folder else {
            throw OneDriveFailure.changed
        }
        return try await list(folder)
    }

    public func openFolderInNewTab(_ item: OneDriveItem?, in expected: OneDrivePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> OneDriveFolderTab {
        let (graph, displayed) = try checkedPage(expected)
        guard let folder = displayed.newTabFolder(for: item) else { throw OneDriveFailure.changed }
        let next = OneDriveFolderLocation(connectionID: UUID(), segments: folder.segments)
        let opened = try await run {
            guard await current() else { throw OneDriveFailure.changed }
            let contents = try await graph.list(next)
            guard await current() else { throw OneDriveFailure.changed }
            return contents
        }
        _ = try checkedPage(expected)
        let fork = OneDriveSession(send: send, receive: receive, graph: graph, page: opened)
        return .init(session: fork, page: opened, origin: displayed.id, selection: item?.id)
    }

    public func findNames(_ query: String, in expected: OneDrivePage) async throws -> OneDrivePage {
        let (graph, displayed) = try checkedPage(expected)
        guard displayed.folder.nameSearch == nil else { throw OneDriveFailure.changed }
        let results = try await run { try await graph.findNames(query, beneath: displayed.folder) }
        _ = try checkedPage(expected)
        page = results
        return results
    }

    public func openSpecialFolder(_ folder: OneDriveSpecialFolder, in expected: OneDrivePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> OneDrivePage {
        let (graph, displayed) = try checkedPage(expected)
        guard displayed.folder.nameSearch == nil else { throw OneDriveFailure.changed }
        let result = try await run {
            guard await current() else { throw OneDriveFailure.changed }
            let opened = try await graph.listSpecialFolder(folder, connectionID: displayed.folder.connectionID)
            guard await current() else { throw OneDriveFailure.changed }
            return opened
        }
        _ = try checkedPage(expected)
        page = result
        return result
    }

    public func openContainingFolder(_ result: OneDriveItem, in expected: OneDrivePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> (page: OneDrivePage, selectedID: UUID) {
        let (graph, displayed) = try checkedPage(expected)
        guard displayed.folder.nameSearch != nil, let selected = displayed.items.first(where: { $0.id == result.id }),
              let parent = selected.searchParent, parent.connectionID == displayed.folder.connectionID,
              parent.segments.starts(with: displayed.folder.segments) else { throw OneDriveFailure.changed }
        let opened = try await run {
            guard await current() else { throw OneDriveFailure.changed }
            let folder = try await graph.list(parent)
            guard let exact = folder.items.first(where: { $0.entry.id == selected.entry.id && $0.isFolder == selected.isFolder
                && $0.name.utf8.elementsEqual(selected.name.utf8) }), await current() else { throw OneDriveFailure.changed }
            return (page: folder, selectedID: exact.id)
        }
        _ = try checkedPage(expected)
        page = opened.page
        return opened
    }

    public func checkStorage(in expected: OneDrivePage) async throws -> OneDriveStorageStatus {
        guard let connection, connection.id == expected.folder.connectionID, page?.id == expected.id else {
            throw OneDriveFailure.changed
        }
        let report = try await run { try await connection.graph.checkStorage() }
        guard page?.id == expected.id else { throw OneDriveFailure.changed }
        return report
    }

    public func versionHistory(for item: OneDriveItem, in expected: OneDrivePage) async throws -> OneDriveRevisionHistory {
        let (graph, file) = try checkedFile(item, in: expected, allowingStaging: true)
        let result = try await run { try await graph.priorVersions(of: file, in: expected.folder) }
        _ = try checkedFile(item, in: expected, allowingStaging: true)
        return .init(item: item, pageID: expected.id, currentVersion: result.current, versions: result.versions,
            isIncomplete: result.isIncomplete)
    }

    public func readTextVersion(_ id: UUID, from history: OneDriveRevisionHistory, in expected: OneDrivePage)
        async throws -> TextDocumentValue {
        try await readVersions(id, from: history, in: expected, includingCurrent: false).saved
    }

    public func compareTextVersion(_ id: UUID, from history: OneDriveRevisionHistory, in expected: OneDrivePage)
        async throws -> TextComparisonDocuments {
        let pair = try await readVersions(id, from: history, in: expected, includingCurrent: true)
        guard let current = pair.current else { throw OneDriveFailure.unsupportedText }
        return .init(left: pair.saved, right: current)
    }

    public func prepareVersionDownload(_ id: UUID, from history: OneDriveRevisionHistory, in expected: OneDrivePage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        guard history.pageID == expected.id, let version = history.versions.first(where: { $0.id == id && $0.canDownload })
        else { throw OneDriveFailure.changed }
        return try await prepareSelectedDownload(history.item, in: expected, to: destination, using: operations,
            chosenCloudRoots: chosenCloudRoots, retaining: access, observing: nil,
            earlier: .init(version: version, current: history.currentVersion), stagingIn: stateDirectory,
            receivedBytes: receivedBytes, confirming: current)
    }

    private struct ReadVersions: Sendable {
        let saved: TextDocumentValue
        let current: TextDocumentValue?
    }

    private func readVersions(_ id: UUID, from history: OneDriveRevisionHistory, in expected: OneDrivePage,
                              includingCurrent: Bool) async throws -> ReadVersions {
        let (graph, file) = try checkedFile(history.item, in: expected, allowingStaging: true)
        guard history.pageID == expected.id, let version = history.versions.first(where: { $0.id == id }),
              version.canReadText, !includingCurrent || history.canCompare
        else { throw OneDriveFailure.changed }
        let result = try await run {
            try await graph.checkPriorVersion(version, current: history.currentVersion, of: file, in: expected.folder)
            let saved = try await graph.readPriorVersion(version, of: file)
            let current = if includingCurrent { try await graph.read(file, in: expected.folder, atMost: Self.maximumTextBytes) }
                else { nil as Data? }
            try await graph.checkPriorVersion(version, current: history.currentVersion, of: file, in: expected.folder)
            do {
                return try ReadVersions(saved: TextDocumentValue.original(saved), current: current.map(TextDocumentValue.original))
            } catch { throw OneDriveFailure.unsupportedText }
        }
        _ = try checkedFile(history.item, in: expected, allowingStaging: true)
        return result
    }

    public func createFolder(named name: String, in expected: OneDrivePage, history: OneDrivePublicationHistory,
                             confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> OneDrivePublicationOutcome {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        return try await run {
            try await Self.createCheckedFolder(named: name, in: displayed.folder, graph: graph,
                history: history, confirming: current).outcome
        }
    }

    public func createEmptyTextFile(named name: String, in expected: OneDrivePage, history: OneDrivePublicationHistory,
                                    confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> OneDrivePublicationOutcome {
        guard Self.acceptsName(name) else { throw FileOperationFailure.invalidRequest }
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        return try await run(deliveringSettlement: true) {
            let folder = displayed.folder
            let intent = OneDrivePublicationIntent(account: graph.account, newTextFile: name, in: folder)
            try await graph.validateNewItemSlot(name, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            let receipt = try await history.add(intent)
            var submitted = false
            do {
                try await graph.validateNewItemSlot(name, in: folder)
                guard await current() else { throw OneDriveFailure.changed }
                try await history.revalidate(receipt)
                try Task.checkCancellation()
                submitted = true
                switch try await graph.submitEmptyText(intent, in: folder) {
                case .occupied:
                    guard try await graph.publicationState(intent, in: folder, compareBytes: false) != .nameVacant else {
                        return .needsReview
                    }
                    return await Self.retirePublication(receipt, in: history) ? .nameInUse : .stoppedWithLocalRecord
                case .accepted(let item):
                    guard try await graph.verifyNewFile(item, with: intent, bytes: Data(), in: folder) else { return .needsReview }
                    try Task.checkCancellation()
                    return await Self.retirePublication(receipt, in: history) ? .created : .createdWithLocalRecord
                }
            } catch {
                if submitted { return .needsReview }
                guard await Self.retirePublication(receipt, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    private struct FolderPublication: Sendable {
        let outcome: OneDrivePublicationOutcome
        let item: OneDriveGraph.Item?

        init(_ outcome: OneDrivePublicationOutcome, item: OneDriveGraph.Item? = nil) {
            self.outcome = outcome
            self.item = item
        }
    }

    private static func createCheckedFolder(named name: String, in folder: OneDriveFolderLocation, graph: OneDriveGraph,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        revalidatingSource: (() async throws -> Void)? = nil) async throws -> FolderPublication {
        let intent = OneDrivePublicationIntent(account: graph.account, name: name, upload: nil, folder: folder)
        try await graph.validateNewItemSlot(intent.name, in: folder)
        let record = try await history.add(intent)
        var submitted = false
        do {
            try await revalidatingSource?()
            try await graph.validateNewItemSlot(intent.name, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            try await history.revalidate(record)
            try Task.checkCancellation()
            submitted = true
            switch try await graph.submitFolder(intent, in: folder) {
            case .occupied:
                guard try await graph.publicationState(intent, in: folder) != .nameVacant else { return .init(.needsReview) }
                return .init(await Self.retirePublication(record, in: history) ? .nameInUse : .stoppedWithLocalRecord)
            case .accepted(let item):
                guard try await graph.verifyNewFolder(item, in: folder) else { return .init(.needsReview) }
                try Task.checkCancellation()
                return .init(await Self.retirePublication(record, in: history) ? .created : .createdWithLocalRecord, item: item)
            }
        } catch {
            if submitted { return .init(.needsReview) }
            guard await Self.retirePublication(record, in: history) else { return .init(.stoppedWithLocalRecord) }
            throw error
        }
    }

    public func uploadLocalFolder(_ source: OneDriveUploadFolder, named name: String, excluding roots: [URL], in expected: OneDrivePage,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> OneDriveFolderUploadReport {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        guard displayed.canUploadFolder else { throw OneDriveFailure.changesUnavailable }
        return try await run(deliveringSettlement: true) {
            try await source.validate(excluding: roots)
            let created = try await Self.createCheckedFolder(named: name, in: displayed.folder, graph: graph, history: history, confirming: current)
            return await Self.uploadFolderContents(source.files, into: created, in: displayed.folder, graph: graph, history: history,
                confirming: current, reporting: progress) { .folderMember(source, $0, excluding: roots) }
        }
    }

    public func copyFolderFromNextcloud(_ source: NextcloudOneDriveFolderCopy, named name: String, in expected: OneDrivePage,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> OneDriveFolderUploadReport {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        guard displayed.canUploadFolder, source.folder.destinationPage == displayed.id else { throw OneDriveFailure.changed }
        let files = source.folder.files.enumerated().map { index, file in
            CloudUploadGroup.File(name: file.name, bytes: file.bytes, source: index)
        }
        return try await run(deliveringSettlement: true) {
            let deadline = ContinuousClock.now + .seconds(90)
            let created = try await Self.createCheckedFolder(named: name, in: displayed.folder, graph: graph, history: history,
                confirming: current, revalidatingSource: { try await source.validate(before: deadline, confirming: current) })
            return await Self.uploadFolderContents(files, into: created, in: displayed.folder, graph: graph, history: history,
                confirming: current, reporting: progress) { .nextcloudFolderMember(source, $0, deadline) }
        }
    }

    public func copyFolderFromGoogleDrive(_ source: GoogleDriveOneDriveFolderCopy, named name: String, in expected: OneDrivePage,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> OneDriveFolderUploadReport {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        guard displayed.canUploadFolder, source.destinationPage == displayed.id,
              OneDrivePublicationIntent.supportsFolderUpload(displayed.folder, creatingLevels: source.containsSubfolders ? 2 : 1)
        else { throw OneDriveFailure.changed }
        return try await run(deliveringSettlement: true) {
            let deadline = ContinuousClock.now + .seconds(90)
            let created = try await Self.createCheckedFolder(named: name, in: displayed.folder, graph: graph, history: history,
                confirming: current, revalidatingSource: { _ = try await source.check(nil, deadline, current) })
            return await Self.publishGoogleDriveContents(source, into: created, in: displayed.folder, graph: graph, history: history,
                before: deadline, confirming: current, reporting: progress)
        }
    }

    private static func publishGoogleDriveContents(_ source: GoogleDriveOneDriveFolderCopy, into created: FolderPublication,
        in destination: OneDriveFolderLocation, graph: OneDriveGraph, history: OneDrivePublicationHistory,
        before deadline: ContinuousClock.Instant, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async -> OneDriveFolderUploadReport {
        guard created.outcome == .created, let root = created.item else { return .init(folder: created.outcome, files: nil) }
        let rootLocation = OneDriveFolderLocation(connectionID: destination.connectionID,
            segments: destination.segments + [.init(id: root.id, name: root.name)])
        let total = source.itemCount
        var verified = 0
        func result(_ stop: CloudUploadGroupReport.Stop? = nil) -> OneDriveFolderUploadReport {
            .init(folder: .created, files: .init(verified: verified, total: total, stop: stop))
        }
        for directory in source.directories {
            let parent: OneDriveFolderLocation, folder: FolderPublication
            if let name = directory.name {
                let path = name + "/"
                do {
                    try Task.checkCancellation()
                    guard await current() else { throw CancellationError() }
                    await progress(verified, total)
                    parent = rootLocation
                    folder = try await createCheckedFolder(named: name, in: parent, graph: graph, history: history,
                        confirming: current, revalidatingSource: { _ = try await source.check(nil, deadline, current) })
                } catch {
                    if Task.isCancelled || error is CancellationError { return result(.cancelled) }
                    return result(.refused(name: path, reason: folderUploadFailureMessage(error)))
                }
                switch folder.outcome {
                case .created: verified += 1
                case .createdWithLocalRecord:
                    verified += 1
                    return result(.localRecord(name: path))
                case .needsReview: return result(.unconfirmed(name: path))
                case .stoppedWithLocalRecord: return result(.localRecord(name: path))
                case .nameInUse: return result(.refused(name: path, reason: OneDriveFailure.nameInUse.userMessage))
                }
            } else {
                parent = destination
                folder = created
            }
            let alreadyVerified = verified
            let uploaded = await uploadFolderContents(directory.files, into: folder, in: parent, graph: graph, history: history,
                confirming: current, reporting: { completed, _ in progress(alreadyVerified + completed, total) }) {
                    .googleDriveFolderMember(source, $0, deadline)
                }
            guard let files = uploaded.files else { return result(.unconfirmed(name: directory.name ?? root.name)) }
            verified += files.verified
            if let stop = files.stop {
                let prefix = directory.name.map { $0 + "/" } ?? ""
                switch stop {
                case .cancelled: return result(.cancelled)
                case .refused(let name, let reason): return result(.refused(name: prefix + name, reason: reason))
                case .unconfirmed(let name): return result(.unconfirmed(name: prefix + name))
                case .localRecord(let name): return result(.localRecord(name: prefix + name))
                case .savedUnderDifferentName(let requested, let actual, let retained):
                    return result(.savedUnderDifferentName(requested: prefix + requested, actual: prefix + actual,
                        localRecordRetained: retained))
                }
            }
        }
        return result()
    }

    public func copyFolderBetweenOneDrivePanes(_ source: OneDriveFolderPaneCopy, named name: String, in expected: OneDrivePage,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> OneDriveFolderUploadReport {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        guard source.purpose == .betweenPanes, source.session !== self, source.destinationPage == displayed.id,
              displayed.canReceiveFolderCopy(source.selected, from: source.page) else { throw OneDriveFailure.changed }
        return try await publishFolderCopy(source, named: name, in: displayed.folder, graph: graph, history: history,
            confirming: current, reporting: progress)
    }

    public func duplicateFolder(_ source: OneDriveFolderPaneCopy, named name: String, in expected: OneDrivePage,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> OneDriveFolderUploadReport {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        guard source.purpose == .duplicate, source.destinationPage == displayed.id, source.page.id == displayed.id,
              source.page.reconnectIdentity == displayed.reconnectIdentity,
              displayed.canDuplicateFolder(source.selected) else { throw OneDriveFailure.changed }
        return try await publishFolderCopy(source, named: name, in: displayed.folder, graph: graph, history: history,
            confirming: current, reporting: progress)
    }

    private func publishFolderCopy(_ source: OneDriveFolderPaneCopy, named name: String, in target: OneDriveFolderLocation,
        graph: OneDriveGraph, history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> OneDriveFolderUploadReport {
        return try await run(deliveringSettlement: true) {
            let deadline = ContinuousClock.now + .seconds(90)
            let created = try await Self.createCheckedFolder(named: name, in: target, graph: graph, history: history,
                confirming: current, revalidatingSource: { _ = try await source.recheck(before: deadline, confirming: current) })
            return await Self.uploadFolderContents(source.files, into: created, in: target, graph: graph, history: history,
                confirming: current, reporting: progress) { .oneDriveFolderMember(source, $0, deadline) }
        }
    }

    private static func uploadFolderContents<Source: Sendable>(_ files: [CloudUploadGroup.File<Source>], into created: FolderPublication,
        in parent: OneDriveFolderLocation, graph: OneDriveGraph, history: OneDrivePublicationHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @MainActor @Sendable (Int, Int) -> Void,
        using copySource: (Source) -> NewCopySource) async -> OneDriveFolderUploadReport {
        guard created.outcome == .created, let item = created.item else { return .init(folder: created.outcome, files: nil) }
        guard let first = files.first else { return .init(folder: .created, files: .init(verified: 0, total: 0, stop: nil)) }
        let report: CloudUploadGroupReport
        do {
            guard await current() else { throw CancellationError() }
            let child = OneDriveFolderLocation(connectionID: parent.connectionID, segments: parent.segments + [.init(id: item.id, name: item.name)])
            let checked = try await graph.list(child, maximumPages: 1)
            guard checked.canCreateFolder, !checked.isIncomplete, checked.items.isEmpty else { throw OneDriveFailure.changed }
            report = await CloudUploadGroup.perform(files, checkingSlot: { file in
                guard await current() else { throw CancellationError() }
                try await graph.validateNewItemSlot(file.name, in: child)
            }, reporting: progress, writing: { file in
                let outcome = try await Self.uploadCheckedCopy(copySource(file.source), named: file.name, in: child,
                    graph: graph, history: history, confirming: current)
                return try Self.groupOutcome(outcome)
            }, message: Self.folderUploadFailureMessage)
        } catch {
            let stop: CloudUploadGroupReport.Stop = if Task.isCancelled || error is CancellationError { .cancelled }
                else { .refused(name: first.name, reason: Self.folderUploadFailureMessage(error)) }
            report = .init(verified: 0, total: files.count, stop: stop)
        }
        return .init(folder: .created, files: report)
    }

    private static func folderUploadFailureMessage(_ error: Error) -> String {
        if let issue = error as? WebDAVFailure { return issue.userMessage }
        if let issue = error as? GoogleDriveFailure { return issue.userMessage }
        return (error as? OneDriveFailure ?? .unavailable).userMessage
    }

    public func uploadNewFile(_ source: OneDriveUploadSelection, named name: String, in expected: OneDrivePage,
                              excluding cloudRoots: [URL], history: OneDrivePublicationHistory,
                              confirming current: @escaping @MainActor @Sendable () -> Bool = { true },
                              progress: (@MainActor @Sendable (OneDriveStagedUploadProgress) -> Void)? = nil)
        async throws -> OneDrivePublicationOutcome {
        guard source.byteCount > OneDriveUploadSelection.maximumBytes else {
            return try await uploadNewCopy(.local(source, excluding: cloudRoots), named: name, in: expected, history: history,
                confirming: current)
        }
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        let receive = self.receive
        return try await run(deliveringSettlement: true) {
            let folder = displayed.folder
            try await graph.validateNewItemSlot(name, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            let staged = try await history.stage(source, excluding: cloudRoots)
            return try await staged.publishing {
                try await Self.uploadStagedCopy($0, named: name, in: folder, graph: graph, history: history,
                    receiving: receive, validatingSource: { try await source.validate(excluding: cloudRoots) },
                    confirming: current, progress: progress)
            }
        }
    }

    public func uploadNewFile(_ source: OneDriveUploadSelection, named name: String, into child: OneDriveItem,
                              in expected: OneDrivePage, excluding cloudRoots: [URL], history: OneDrivePublicationHistory,
                              confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDrivePublicationOutcome {
        let (graph, displayed) = try checkedPage(expected)
        guard Self.acceptsName(name), source.byteCount <= OneDriveUploadSelection.maximumBytes else {
            throw FileOperationFailure.invalidRequest
        }
        guard let target = displayed.childUploadFolder(child) else { throw OneDriveFailure.changed }
        return try await run(deliveringSettlement: true) {
            try await Self.uploadCheckedCopy(.local(source, excluding: cloudRoots), named: name, in: target.location,
                graph: graph, history: history, confirming: current, matchingFolderRevision: target.revision)
        }
    }

    public func duplicateFile(_ item: OneDriveItem, named name: String, in expected: OneDrivePage, history: OneDrivePublicationHistory,
                              confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDrivePublicationOutcome {
        let (_, file) = try checkedFile(item, in: expected)
        guard file.canDuplicateData else { throw OneDriveFailure.unsupportedFile }
        return try await uploadNewCopy(.sameFolder(file), named: name, in: expected, history: history,
            deliveringSettlement: true, confirming: current)
    }

    public func copyEarlierVersion(_ id: UUID, from versions: OneDriveRevisionHistory, named name: String,
        in expected: OneDrivePage, history: OneDrivePublicationHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> OneDrivePublicationOutcome {
        let (_, file) = try checkedFile(versions.item, in: expected)
        guard versions.pageID == expected.id, let earlier = versions.versions.first(where: { $0.id == id }),
              earlier.canCopyToNewFile, file.canDuplicateData else { throw OneDriveFailure.changed }
        guard Self.acceptsRename(name, from: file.name) else { throw FileOperationFailure.invalidRequest }
        return try await uploadNewCopy(.earlierVersion(earlier, versions.currentVersion, file), named: name, in: expected,
            history: history, deliveringSettlement: true, confirming: current)
    }

    public func restoreEarlierVersion(_ id: UUID, from versions: OneDriveRevisionHistory, in expected: OneDrivePage,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> OneDriveVersionRestoreOutcome {
        let (graph, file) = try checkedFile(versions.item, in: expected)
        let (_, displayed) = try checkedPage(expected)
        guard displayed.canCreateFolder, versions.canRestore else { throw OneDriveFailure.changesUnavailable }
        guard versions.pageID == displayed.id, let earlier = versions.versions.first(where: { $0.id == id && $0.canRestore })
        else { throw OneDriveFailure.changed }
        let folder = displayed.folder
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw OneDriveFailure.changed }
            let restore = try await graph.prepareVersionRestore(earlier, current: versions.currentVersion, of: file, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            let intent = OneDrivePublicationIntent(account: graph.account, restoring: restore, in: folder)
            let receipt = try await history.add(intent)
            var submitted = false
            do {
                try await graph.checkPriorVersion(earlier, current: restore.current, of: file, in: folder, requiringUnshared: true)
                guard await current() else { throw OneDriveFailure.changed }
                try await history.revalidate(receipt)
                try Task.checkCancellation()
                submitted = true
                try await graph.submitVersionRestore(intent, in: folder)
                guard try await graph.versionRestoreState(intent, in: folder) == .earlierVersionRestored else { return .needsReview }
                return await Self.retirePublication(receipt, in: history) ? .restored : .restoredWithLocalRecord
            } catch {
                if submitted { return .needsReview }
                guard await Self.retirePublication(receipt, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    public func publishTextCopy(_ contents: TextDocumentValue, named name: String, in expected: OneDrivePage,
                                history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> OneDrivePublicationOutcome {
        let size = contents.encoded.count
        guard size <= Self.maximumTextBytes else { throw OneDriveFailure.invalidDraft }
        if size == 0 {
            return try await createEmptyTextFile(named: name, in: expected, history: history, confirming: current)
        }
        return try await uploadNewCopy(.draft(contents), named: name, in: expected, history: history,
            deliveringSettlement: true, confirming: current)
    }

    /// Publish a checked draft under the original name after saving a verified
    /// second copy. The previous DriveItem remains in OneDrive's Recycle Bin.
    public func replaceTextWithDraft(_ contents: TextDocumentValue, original item: OneDriveItem, temporaryName: String,
        in expected: OneDrivePage, history: OneDrivePublicationHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveDraftReplacementOutcome {
        let bytes = contents.encoded
        guard (0...Self.maximumTextBytes).contains(bytes.count) else { throw OneDriveFailure.invalidDraft }
        let (graph, original) = try checkedFile(item, in: expected)
        let folder = expected.folder
        guard expected.canReplaceTextDraft(item), let prior = original.renameRevision, item.entry.renameRevision == prior,
              OneDrivePublicationIntent.validName(temporaryName),
              !OneDrivePublicationIntent.matches(prior.originalName, temporaryName)
        else { throw OneDriveFailure.changed }
        let edited = try OneDriveUploadFingerprint(bytes)
        let trash = OneDrivePublicationIntent(account: graph.account, trash: prior, folder: folder)
        return try await run(deliveringSettlement: true) {
            try await graph.checkTrash(trash, in: folder, checkingCheckout: true)
            let before = try await graph.read(original, in: folder, atMost: Self.maximumTextBytes, requiringUnshared: true)
            _ = try TextDocumentValue.original(before)
            let previous = try OneDriveUploadFingerprint(before)
            guard await current() else { throw OneDriveFailure.changed }
            if before == bytes { return .unchanged }
            guard previous.sha256 != edited.sha256 else { throw OneDriveFailure.changed }
            let copy = try await Self.uploadCheckedCopyResult(.draft(contents), named: temporaryName, in: folder,
                graph: graph, history: history, confirming: current, excluding: prior.itemID)
            switch copy.outcome {
            case .nameInUse: throw OneDriveFailure.nameInUse
            case .needsReview, .stoppedWithLocalRecord: return .draftCopyUnconfirmed
            case .createdWithLocalRecord: return .verifiedDraftLeft
            case .created: break
            }
            guard let copied = copy.verifiedItem, let prepared = copied.renameRevision,
                  prepared.itemID != prior.itemID, await current() else { return .verifiedDraftLeft }
            let intent = OneDrivePublicationIntent(account: graph.account,
                replacing: .init(original: prior, prepared: prepared, originalContents: previous, editedContents: edited),
                in: folder)
            let receipt: OneDrivePublicationHistory.Reservation
            do {
                try await graph.checkTrash(trash, in: folder, checkingCheckout: true)
                guard try await graph.replacementFileMatches(prepared, contents: edited, in: folder),
                      await current() else { return .verifiedDraftLeft }
                receipt = try await history.add(intent)
            } catch { return .verifiedDraftLeft }
            var originalSubmitted = false
            do {
                try await history.reserveDraftSubmission(receipt)
                try await graph.checkTrash(trash, in: folder, checkingCheckout: true)
                guard await current() else { throw OneDriveFailure.changed }
                // The conditional Recycle Bin request protects the original's
                // revision. Recheck the independent edited copy last.
                guard (try? await graph.replacementFileMatches(prepared, contents: edited, in: folder)) == true else {
                    return await Self.retirePublication(receipt, in: history) ? .editedCopyUnavailable : .needsReview
                }
                guard await current() else { throw OneDriveFailure.changed }
                try Task.checkCancellation()
                originalSubmitted = true
                guard try await graph.submitTrash(trash, in: folder) else {
                    return await Self.retirePublication(receipt, in: history) ? .verifiedDraftLeft : .needsReview
                }
                // Settle the acknowledged Recycle Bin step locally even when
                // Stop cancelled the worker as Graph returned its response.
                try await Task.detached(priority: .utility) {
                    try await history.markDraftSubmissionReady(receipt)
                }.value
                try Task.checkCancellation()
                return try await Self.publishDraftReplacement(receipt, afterAcknowledgedTrashOf: bytes,
                    in: folder, using: graph, history: history, confirming: current)
            } catch {
                if originalSubmitted { return .needsReview }
                return await Self.retirePublication(receipt, in: history) ? .verifiedDraftLeft : .needsReview
            }
        }
    }

    /// This only checks private custody. The selected sibling and Recycle Bin
    /// state are checked live after the user confirms Finish Publishing.
    public func canFinishDraftReplacement(_ review: OneDrivePublicationReview, in expected: OneDrivePage,
                                           history: OneDrivePublicationHistory) async throws -> Bool {
        let (graph, displayed) = try checkedPage(expected)
        guard graph.allowsChanges, displayed.canCreateFolder, !displayed.isIncomplete, review.intent.account == graph.account,
              review.intent.matches(displayed.folder), review.intent.draftReplacement != nil else { return false }
        let available = try await run {
            let receipt = try await history.reserve(review)
            return try await history.hasUnusedDraftSubmission(receipt)
        }
        _ = try checkedPage(expected)
        return available
    }

    /// Recover only the final create. Existing or possibly submitted copies
    /// remain review-only, and this path never touches the original item.
    public func finishDraftReplacement(_ review: OneDrivePublicationReview, in expected: OneDrivePage,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> OneDriveDraftReplacementOutcome {
        let (graph, displayed) = try checkedPage(expected)
        let folder = displayed.folder
        guard graph.allowsChanges, displayed.canCreateFolder, !displayed.isIncomplete, review.intent.account == graph.account,
              review.intent.matches(folder), review.intent.draftReplacement != nil else { throw OneDriveFailure.changed }
        return try await run(deliveringSettlement: true) {
            let receipt = try await history.reserve(review)
            do {
                return try await Self.publishDraftReplacement(receipt, in: folder, using: graph,
                    history: history, confirming: current)
            } catch { return .needsReview }
        }
    }

    private static func publishDraftReplacement(_ receipt: OneDrivePublicationHistory.Reservation, afterAcknowledgedTrashOf expectedBytes: Data? = nil,
        in folder: OneDriveFolderLocation, using graph: OneDriveGraph, history: OneDrivePublicationHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveDraftReplacementOutcome {
        let intent = receipt.intent
        guard let draft = intent.draftReplacement, intent.account == graph.account, intent.matches(folder),
              await current(), try await history.hasUnusedDraftSubmission(receipt) else { return .needsReview }
        let original = OneDrivePublicationIntent(account: graph.account, trash: draft.original, folder: folder)
        guard try await graph.reviewTrashState(original, in: folder) == .trashReportedDeleted,
              let bytes = try await graph.replacementFileContents(draft.prepared, contents: draft.editedContents, in: folder),
              expectedBytes == nil || expectedBytes == bytes,
              await current() else { return .needsReview }
        _ = try TextDocumentValue.original(bytes)
        let publish = OneDrivePublicationIntent(account: graph.account, name: intent.name, upload: draft.editedContents, folder: folder)
        try await graph.validateNewItemSlot(publish.name, in: folder)
        guard await current() else { return .needsReview }
        let address = try await graph.beginNewUpload(publish, in: folder)
        guard try await graph.reviewTrashState(original, in: folder) == .trashReportedDeleted,
              try await graph.replacementFileMatches(draft.prepared, contents: draft.editedContents, in: folder)
        else {
            await graph.cancelUploadSession(address)
            return .needsReview
        }
        if !OneDriveGraph.isSharePointUploadHost(address.url) {
            try await graph.validateNewItemSlot(publish.name, in: folder)
        }
        guard await current() else {
            await graph.cancelUploadSession(address)
            return .needsReview
        }
        try Task.checkCancellation()
        try await history.claimDraftSubmission(receipt)
        guard await current(), !Task.isCancelled else {
            await graph.cancelUploadSession(address)
            // This branch still owns the claim and has not invoked the upload.
            try await Task.detached(priority: .utility) {
                try await history.restoreUnsentDraftClaim(receipt)
            }.value
            return .needsReview
        }
        guard case .accepted(let result) = try await graph.submitUpload(bytes, with: publish, at: address, in: folder),
              result.id != draft.original.itemID, result.id != draft.prepared.itemID,
              let installed = try await graph.verifiedNewFile(result, with: publish, bytes: bytes, in: folder),
              let installedRevision = installed.renameRevision,
              try await graph.reviewTrashState(original, in: folder) == .trashReportedDeleted,
              try await graph.replacementFileMatches(draft.prepared, contents: draft.editedContents, in: folder),
              try await graph.replacementFileMatches(installedRevision, contents: draft.editedContents, in: folder)
        else { return .needsReview }
        return await retirePublication(receipt, in: history) ? .published : .publishedWithLocalRecord
    }

    public func dropboxCopySource(_ item: OneDriveItem, in expected: OneDrivePage) throws -> OneDriveDropboxSource {
        let (_, selected) = try checkedFile(item, in: expected)
        guard let witness = selected.witness, witness.length <= DropboxUploadSelection.maximumBytes else {
            throw OneDriveFailure.unsupportedFile
        }
        return .init(session: self, page: expected, item: item)
    }

    public func nextcloudCopySource(_ item: OneDriveItem, in expected: OneDrivePage) throws -> OneDriveNextcloudSource {
        let (_, file) = try checkedFile(item, in: expected)
        guard file.canDuplicateData, file.witness.map({ $0.length <= NextcloudUploadSource.maximumBytes }) == true
        else { throw OneDriveFailure.unsupportedFile }
        return .init(session: self, page: expected, item: item)
    }

    public func oneDrivePaneCopySource(_ item: OneDriveItem, in expected: OneDrivePage) throws -> OneDrivePaneCopySource {
        let (_, file) = try checkedFile(item, in: expected, allowingStaging: true)
        guard !expected.isIncomplete, file.canDuplicateData || file.stagedCopyLength != nil else { throw OneDriveFailure.unsupportedFile }
        return .init(session: self, page: expected, item: item, earlier: nil)
    }

    public func priorVersionPaneCopySource(_ id: UUID, from versions: OneDriveRevisionHistory, in expected: OneDrivePage,
        to destination: OneDrivePage) throws -> OneDrivePaneCopySource {
        let (_, file) = try checkedFile(versions.item, in: expected)
        guard versions.pageID == expected.id, destination.canReceiveFileCopy(from: expected), file.canDuplicateData,
              let version = versions.versions.first(where: { $0.id == id && $0.canCopyToNewFile }) else {
            throw OneDriveFailure.changed
        }
        return .init(session: self, page: expected, item: versions.item,
            earlier: .init(version: version, head: versions.currentVersion, receivingPage: destination.id))
    }

    func checkEarlierPaneCopy(_ source: OneDrivePaneCopySource, reading: Bool,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> Data? {
        let (graph, file) = try checkedFile(source.item, in: source.page)
        guard source.session === self, let earlier = source.earlier, file.canDuplicateData else { throw OneDriveFailure.changed }
        let folder = source.page.folder
        let bytes: Data? = try await run {
            guard await current() else { throw OneDriveFailure.changed }
            try await graph.checkPriorVersion(earlier.version, current: earlier.head, of: file, in: folder, requiringUnshared: true)
            guard await current() else { throw OneDriveFailure.changed }
            guard reading else { return nil }
            let body = try await graph.readPriorVersion(earlier.version, of: file, upTo: OneDriveUploadSelection.maximumBytes)
            try await graph.checkPriorVersion(earlier.version, current: earlier.head, of: file, in: folder, requiringUnshared: true)
            guard await current() else { throw OneDriveFailure.changed }
            return body
        }
        _ = try checkedFile(source.item, in: source.page)
        return bytes
    }

    func readCopySource(_ item: OneDriveItem, in page: OneDrivePage, maximum: Int, requiringUnshared: Bool) async throws -> Data {
        let (graph, file) = try checkedFile(item, in: page)
        let bytes = try await run {
            try await graph.read(file, in: page.folder, atMost: maximum, requiringUnshared: requiringUnshared)
        }
        _ = try checkedFile(item, in: page)
        return bytes
    }

    func revalidateCopySource(_ item: OneDriveItem, in page: OneDrivePage, requiringUnshared: Bool, allowingStaging: Bool = false)
        async throws {
        let (graph, file) = try checkedFile(item, in: page, allowingStaging: allowingStaging)
        try await run {
            try await graph.checkSelectedItem(file, in: page.folder, requiringUnshared: requiringUnshared,
                stagedDownload: allowingStaging && file.stagedWitness != nil)
        }
        _ = try checkedFile(item, in: page, allowingStaging: allowingStaging)
    }

    private func receivePaneCopy(_ source: OneDrivePaneCopySource, into spool: ProviderTransferSpool,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        progress: (@MainActor @Sendable (OneDriveStagedUploadProgress) -> Void)?) async throws {
        let (graph, file) = try checkedFile(source.item, in: source.page, allowingStaging: true)
        guard file.stagedCopyLength != nil else { throw OneDriveFailure.unsupportedFile }
        try await run { [receive] in
            try await graph.receiveCheckedFile(file, in: source.page.folder, stagedDownload: file.stagedWitness != nil,
                requiringUnshared: true, receiving: receive, confirming: current, progress: { received, total in
                    await progress?(.receiving(received, total: total))
                }) { try await spool.append($0, offset: $1) }
        }
        _ = try checkedFile(source.item, in: source.page, allowingStaging: true)
    }

    public func copyFromConnectedFolder(_ source: OneDriveConnectedCopy, named name: String, in expected: OneDrivePage,
                                        into child: OneDriveItem? = nil,
                                        history: OneDrivePublicationHistory,
                                        progress: (@MainActor @Sendable (OneDriveStagedUploadProgress) -> Void)? = nil,
                                        confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> OneDrivePublicationOutcome {
        if case .googleDrive(let selected) = source {
            guard selected.destinationPage == expected.id, selected.destinationItem == child?.id,
                  selected.workspaceFormat?.matchesFilename(name) != false else { throw OneDriveFailure.changed }
        } else if child != nil {
            throw OneDriveFailure.changed
        }
        if let child {
            let (graph, displayed) = try checkedPage(expected)
            guard Self.acceptsName(name), let target = displayed.childUploadFolder(child) else { throw OneDriveFailure.changed }
            return try await run(deliveringSettlement: true) {
                try await Self.uploadCheckedCopy(.connected(source), named: name, in: target.location,
                    graph: graph, history: history, confirming: current, matchingFolderRevision: target.revision)
            }
        }
        if case .oneDrive(let selected) = source {
            let (_, displayed) = try checkedPage(expected)
            guard selected.session !== self, displayed.canReceiveFileCopy(from: selected.page) else { throw OneDriveFailure.changed }
            if let earlier = selected.earlier {
                guard earlier.receivingPage == displayed.id else { throw OneDriveFailure.changed }
            } else if let length = selected.item.entry.stagedCopyLength {
                let (graph, target) = try checkedNewItem(name, in: expected)
                let folder = target.folder
                return try await run(deliveringSettlement: true) { [receive] in
                    try await graph.validateNewItemSlot(name, in: folder)
                    guard await current() else { throw OneDriveFailure.changed }
                    let staged = try await history.stageCopy(length: length) {
                        try await selected.session.receivePaneCopy(selected, into: $0, confirming: current, progress: progress)
                    }
                    return try await staged.publishing {
                        try await Self.uploadStagedCopy($0, named: name, in: folder, from: selected.item.entry.id,
                            graph: graph, history: history, receiving: receive, validatingSource: {
                                try await selected.session.revalidateCopySource(selected.item, in: selected.page,
                                    requiringUnshared: true, allowingStaging: true)
                            }, confirming: current, progress: progress)
                    }
                }
            }
        }
        return try await uploadNewCopy(.connected(source), named: name, in: expected, history: history,
            deliveringSettlement: true, confirming: current)
    }

    public func uploadNewFiles(_ sources: [OneDriveUploadSelection], excluding cloudRoots: [URL], in expected: OneDrivePage,
                               history: OneDrivePublicationHistory,
                               confirming current: @escaping @MainActor @Sendable () -> Bool,
                               reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> CloudUploadGroupReport {
        let (graph, displayed) = try checkedPage(expected)
        guard displayed.canCreateFolder else { throw OneDriveFailure.changesUnavailable }
        let files = sources.map { CloudUploadGroup.File(name: $0.name, bytes: $0.byteCount, source: $0) }
        guard CloudUploadGroup.valid(files, acceptsName: Self.acceptsName, matches: OneDrivePublicationIntent.matches)
        else { throw OneDriveFailure.invalidUploadGroup }
        return try await run(deliveringSettlement: true) {
            await CloudUploadGroup.perform(files, checkingSlot: { file in
                guard await current() else { throw OneDriveFailure.changed }
                guard !displayed.items.contains(where: { OneDrivePublicationIntent.matches($0.name, file.name) })
                else { throw OneDriveFailure.nameInUse }
                try await graph.validateNewItemSlot(file.name, in: displayed.folder)
                try await file.source.validate(excluding: cloudRoots)
            }, reporting: progress, writing: { file in
                let outcome = try await Self.uploadCheckedCopy(.local(file.source, excluding: cloudRoots), named: file.name,
                    in: displayed.folder, graph: graph, history: history, confirming: current)
                return try Self.groupOutcome(outcome)
            }, message: { ($0 as? OneDriveFailure ?? .unavailable).userMessage })
        }
    }

    private static func groupOutcome(_ outcome: OneDrivePublicationOutcome) throws -> CloudUploadGroup.Outcome {
        switch outcome {
        case .created: return .verified
        case .createdWithLocalRecord: return .verifiedWithRecord
        case .nameInUse: throw OneDriveFailure.nameInUse
        case .needsReview: return .unconfirmed
        case .stoppedWithLocalRecord: return .stoppedWithRecord
        }
    }

    private enum NewCopySource: Sendable {
        case local(OneDriveUploadSelection, excluding: [URL])
        case folderMember(OneDriveUploadFolder, ResidentLocalFileSource, excluding: [URL])
        case nextcloudFolderMember(NextcloudOneDriveFolderCopy, Int, ContinuousClock.Instant)
        case googleDriveFolderMember(GoogleDriveOneDriveFolderCopy, Int, ContinuousClock.Instant)
        case oneDriveFolderMember(OneDriveFolderPaneCopy, Int, ContinuousClock.Instant)
        case connected(OneDriveConnectedCopy)
        case draft(TextDocumentValue)
        case sameFolder(OneDriveGraph.Item)
        case earlierVersion(OneDrivePriorVersion, OneDriveVersionMetadata, OneDriveGraph.Item)

        var originalFile: OneDriveGraph.Item? {
            switch self {
            case .sameFolder(let file), .earlierVersion(_, _, let file): file
            case .connected(.oneDrive(let source)) where source.earlier != nil: source.item.entry
            default: nil
            }
        }

        func recheckOriginal(in folder: OneDriveFolderLocation, with graph: OneDriveGraph) async throws {
            switch self {
            case .sameFolder(let file):
                try await graph.checkSelectedItem(file, in: folder, requiringUnshared: true)
            case .earlierVersion(let earlier, let current, let file):
                try await graph.checkPriorVersion(earlier, current: current, of: file, in: folder, requiringUnshared: true)
            case .connected(.oneDrive(let source)) where source.earlier != nil:
                _ = try await source.session.checkEarlierPaneCopy(source, reading: false)
            default: break
            }
        }

        func read(from graph: OneDriveGraph, in folder: OneDriveFolderLocation,
                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
            switch self {
            case .local(let source, let roots):
                let bytes = try await source.read(excluding: roots)
                guard bytes.count == source.byteCount else { throw OneDriveFailure.localUploadChanged }
                return bytes
            case .folderMember(let folder, let file, let roots):
                let bytes = try await folder.read(file, excluding: roots)
                guard bytes.count == file.byteCount else { throw OneDriveFailure.localUploadChanged }
                return bytes
            case .nextcloudFolderMember(let source, let index, let deadline):
                return try await source.readFile(at: index, before: deadline, confirming: current)
            case .googleDriveFolderMember(let source, let index, let deadline):
                guard let body = try await source.check(index, deadline, current) else { throw GoogleDriveFailure.changed }
                return body
            case .oneDriveFolderMember(let source, let index, let deadline):
                guard let contents = try await source.recheck(index, before: deadline, confirming: current)
                else { throw OneDriveFailure.changed }
                return contents
            case .connected(let source): return try await source.read(confirming: current)
            case .draft(let contents):
                return contents.encoded
            case .sameFolder(let file):
                return try await graph.read(file, in: folder, atMost: OneDriveUploadSelection.maximumBytes, requiringUnshared: true)
            case .earlierVersion(let earlier, _, let file):
                try await recheckOriginal(in: folder, with: graph)
                let body = try await graph.readPriorVersion(earlier, of: file, upTo: OneDriveUploadSelection.maximumBytes)
                try await recheckOriginal(in: folder, with: graph)
                return body
            }
        }
    }

    private func uploadNewCopy(_ source: NewCopySource, named name: String, in expected: OneDrivePage,
                               history: OneDrivePublicationHistory, deliveringSettlement: Bool = false,
                               confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> OneDrivePublicationOutcome {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        return try await run(deliveringSettlement: deliveringSettlement) {
            try await Self.uploadCheckedCopy(source, named: name, in: displayed.folder, graph: graph,
                history: history, confirming: current)
        }
    }

    private static func uploadCheckedCopy(_ source: NewCopySource, named name: String, in folder: OneDriveFolderLocation,
                                          graph: OneDriveGraph, history: OneDrivePublicationHistory,
                                          confirming current: @escaping @MainActor @Sendable () -> Bool,
                                          matchingFolderRevision: OneDriveFolderRevision? = nil) async throws -> OneDrivePublicationOutcome {
        try await uploadCheckedCopyResult(source, named: name, in: folder, graph: graph, history: history,
            confirming: current, matchingFolderRevision: matchingFolderRevision).outcome
    }

    private struct CheckedCopyResult {
        let outcome: OneDrivePublicationOutcome
        let verifiedItem: OneDriveGraph.Item?

        init(_ outcome: OneDrivePublicationOutcome, verifiedItem: OneDriveGraph.Item? = nil) {
            self.outcome = outcome
            self.verifiedItem = verifiedItem
        }
    }

    private static func uploadCheckedCopyResult(_ source: NewCopySource, named name: String, in folder: OneDriveFolderLocation,
                                                graph: OneDriveGraph, history: OneDrivePublicationHistory,
                                                confirming current: @escaping @MainActor @Sendable () -> Bool,
                                                matchingFolderRevision: OneDriveFolderRevision? = nil,
                                                excluding originalID: String? = nil) async throws -> CheckedCopyResult {
        try await graph.validateNewItemSlot(name, in: folder, matchingRevision: matchingFolderRevision)
        guard await current() else { throw OneDriveFailure.changed }
        let bytes = try await source.read(from: graph, in: folder, confirming: current)
        let upload = try OneDriveUploadFingerprint(bytes)
        let intent = OneDrivePublicationIntent(account: graph.account, name: name, upload: upload, folder: folder)
        let record = try await history.add(intent)
        var submitted = false
        var activeUploadAddress: OneDriveGraph.UploadAddress?
        do {
            try await graph.validateNewItemSlot(name, in: folder, matchingRevision: matchingFolderRevision)
            guard await current() else { throw OneDriveFailure.changed }
            try await history.revalidate(record)
            try Task.checkCancellation()
            if bytes.isEmpty {
                submitted = true
                switch try await graph.submitEmptyText(intent, in: folder) {
                case .occupied:
                    guard try await graph.publicationState(intent, in: folder, compareBytes: false) != .nameVacant else { return .init(.needsReview) }
                    return .init(await Self.retirePublication(record, in: history) ? .nameInUse : .stoppedWithLocalRecord)
                case .accepted(let item):
                    guard item.id != originalID, item.id != source.originalFile?.id else { return .init(.needsReview) }
                    guard let verified = try await graph.verifiedNewFile(item, with: intent, bytes: bytes, in: folder)
                    else { return .init(.needsReview) }
                    try await source.recheckOriginal(in: folder, with: graph)
                    try Task.checkCancellation()
                    return .init(await Self.retirePublication(record, in: history) ? .created : .createdWithLocalRecord,
                        verifiedItem: verified)
                }
            }
            let address = try await graph.beginNewUpload(intent, in: folder)
            activeUploadAddress = address
            let checksPostTicketVacancy = !OneDriveGraph.isSharePointUploadHost(address.url)
            switch source {
            case .local(let source, let roots):
                if checksPostTicketVacancy {
                    try await graph.validateNewItemSlot(name, in: folder, matchingRevision: matchingFolderRevision)
                }
                guard await current() else { throw OneDriveFailure.changed }
                try await source.validate(excluding: roots)
            case .folderMember(let source, _, let roots):
                if checksPostTicketVacancy { try await graph.validateNewItemSlot(name, in: folder) }
                guard await current() else { throw OneDriveFailure.changed }
                try await source.validate(excluding: roots)
            case .connected(let source):
                guard await current() else { throw OneDriveFailure.changed }
                try await source.revalidate(confirming: current)
                if checksPostTicketVacancy {
                    try await graph.validateNewItemSlot(name, in: folder, matchingRevision: matchingFolderRevision)
                }
                if case .oneDrive(let pane) = source, pane.earlier != nil {
                    _ = try await pane.session.checkedFile(pane.item, in: pane.page)
                }
            case .nextcloudFolderMember(let source, _, let deadline):
                try await source.validate(before: deadline, confirming: current)
                if checksPostTicketVacancy { try await graph.validateNewItemSlot(name, in: folder) }
            case .googleDriveFolderMember(let source, _, let deadline):
                _ = try await source.check(nil, deadline, current)
                if checksPostTicketVacancy { try await graph.validateNewItemSlot(name, in: folder) }
            case .oneDriveFolderMember(let source, _, let deadline):
                _ = try await source.recheck(before: deadline, confirming: current)
                if checksPostTicketVacancy { try await graph.validateNewItemSlot(name, in: folder) }
            case .draft:
                if checksPostTicketVacancy { try await graph.validateNewItemSlot(name, in: folder) }
            case .sameFolder, .earlierVersion:
                if checksPostTicketVacancy { try await graph.validateNewItemSlot(name, in: folder) }
                guard await current() else { throw OneDriveFailure.changed }
                try await source.recheckOriginal(in: folder, with: graph)
            }
            guard await current() else { throw OneDriveFailure.changed }
            try await history.revalidate(record)
            try Task.checkCancellation()
            submitted = true
            switch try await graph.submitUpload(bytes, with: intent, at: address, in: folder) {
            case .occupied:
                guard try await graph.publicationState(intent, in: folder, compareBytes: false) != .nameVacant else { return .init(.needsReview) }
                return .init(await Self.retirePublication(record, in: history) ? .nameInUse : .stoppedWithLocalRecord)
            case .accepted(let item):
                guard item.id != originalID, item.id != source.originalFile?.id else { return .init(.needsReview) }
                guard let verified = try await graph.verifiedNewFile(item, with: intent, bytes: bytes, in: folder)
                else { return .init(.needsReview) }
                try await source.recheckOriginal(in: folder, with: graph)
                try Task.checkCancellation()
                return .init(await Self.retirePublication(record, in: history) ? .created : .createdWithLocalRecord,
                    verifiedItem: verified)
            }
        } catch {
            if !submitted, let activeUploadAddress { await graph.cancelUploadSession(activeUploadAddress) }
            if submitted { return .init(.needsReview) }
            guard await Self.retirePublication(record, in: history) else { return .init(.stoppedWithLocalRecord) }
            throw error
        }
    }

    private static func uploadStagedCopy(_ staged: OneDriveStagedUpload, named name: String, in folder: OneDriveFolderLocation,
        from originalID: String? = nil, graph: OneDriveGraph,
        history: OneDrivePublicationHistory, receiving receive: @escaping OneDriveGraph.Stream,
        validatingSource: () async throws -> Void,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        progress: (@MainActor @Sendable (OneDriveStagedUploadProgress) -> Void)?) async throws -> OneDrivePublicationOutcome {
        let intent = OneDrivePublicationIntent(account: graph.account, name: name, stagedUpload: staged.fingerprint, folder: folder)
        let record = try await history.add(intent)
        var submitted = false
        var activeUploadAddress: OneDriveGraph.UploadAddress?
        do {
            try await graph.validateNewItemSlot(name, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            try await history.revalidate(record)
            try Task.checkCancellation()
            var address = try await graph.beginNewUpload(intent, in: folder)
            activeUploadAddress = address
            let checksPostTicketVacancy = !OneDriveGraph.isSharePointUploadHost(address.url)
            let total = staged.body.length
            await progress?(.transmitting(0, total: total))
            for start in stride(from: 0, to: total, by: OneDriveGraph.uploadPartBytes) {
                let end = min(start + OneDriveGraph.uploadPartBytes, total)
                let bytes = try await staged.body.readUploadPart(start..<end, maximumBytes: OneDriveGraph.uploadPartBytes)
                if start == 0 || end == total {
                    if checksPostTicketVacancy {
                        do { try await graph.validateNewItemSlot(name, in: folder) }
                        catch OneDriveFailure.nameInUse {
                            return await Self.retirePublication(record, in: history) ? .nameInUse : .stoppedWithLocalRecord
                        }
                    }
                    try await validatingSource()
                }
                guard await current() else { throw OneDriveFailure.changed }
                try await history.revalidate(record)
                try Task.checkCancellation()
                let request = try graph.stagedUploadRequest(bytes, offset: start, with: intent, at: address, in: folder)
                submitted = true
                switch try await graph.sendStagedUploadPart(request, end: end, with: intent, at: address, in: folder) {
                case .progress(let updatedAddress):
                    address = updatedAddress
                    activeUploadAddress = updatedAddress
                    await progress?(.transmitting(end, total: total))
                case .occupied:
                    guard try await graph.publicationState(intent, in: folder, compareBytes: false) != .nameVacant
                    else { return .needsReview }
                    return await Self.retirePublication(record, in: history) ? .nameInUse : .stoppedWithLocalRecord
                case .accepted(let id):
                    guard id != originalID else { return .needsReview }
                    await progress?(.verifying(total: total))
                    try Task.checkCancellation()
                    // An acknowledged local upload can finish readback after the browser moves on.
                    guard try await graph.publicationState(intent, in: folder, receiving: receive, expectedID: id,
                        confirming: { !Task.isCancelled && (originalID == nil || current()) }) == .matchingFileVisible
                    else { return .needsReview }
                    if originalID != nil { try await validatingSource() }
                    try Task.checkCancellation()
                    return await Self.retirePublication(record, in: history) ? .created : .createdWithLocalRecord
                }
            }
            return .needsReview
        } catch {
            if !submitted, let activeUploadAddress { await graph.cancelUploadSession(activeUploadAddress) }
            if submitted { return .needsReview }
            guard await Self.retirePublication(record, in: history) else { return .stoppedWithLocalRecord }
            throw error
        }
    }

    public func pendingPublications(in expected: OneDrivePage, history: OneDrivePublicationHistory) async throws -> [OneDrivePublicationReview] {
        let (graph, _) = try checkedPage(expected)
        return try await run { try await history.pending(account: graph.account) }
    }

    public func hasLocalActivity(in expected: OneDrivePage, history: OneDrivePublicationHistory) async throws -> Bool {
        let (graph, _) = try checkedPage(expected)
        guard !slot.isBusy else { throw OneDriveFailure.busy }
        let records = try await history.pending(account: graph.account)
        let (current, _) = try checkedPage(expected)
        guard current.account == graph.account else { throw OneDriveFailure.changed }
        return !records.isEmpty
    }

    public func renameFile(_ item: OneDriveItem, to name: String, in expected: OneDrivePage,
                           history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> OneDriveRenameOutcome {
        try await renameItem(item, to: name, in: expected, kind: nil, history: history, confirming: current)
    }

    public func renameFolder(_ item: OneDriveItem, to name: String, in expected: OneDrivePage,
                             history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> OneDriveRenameOutcome {
        try await renameItem(item, to: name, in: expected, kind: .folder, history: history, confirming: current)
    }

    private func renameItem(_ item: OneDriveItem, to name: String, in expected: OneDrivePage, kind: OneDriveItemRevision.Kind?,
                            history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> OneDriveRenameOutcome {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        guard let selected = displayed.items.first(where: { $0.id == item.id }), selected.canRename,
              let rename = selected.entry.renameRevision, rename.kind == kind,
              Self.acceptsRename(name, from: rename.originalName) else { throw OneDriveFailure.changed }
        let folder = displayed.folder
        let intent = OneDrivePublicationIntent(account: graph.account, name: name, rename: rename, folder: folder)
        return try await run(deliveringSettlement: true) {
            try await graph.checkRename(intent, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            let receipt = try await history.add(intent)
            var submitted = false
            do {
                try await graph.checkRename(intent, in: folder)
                guard await current() else { throw OneDriveFailure.changed }
                try await history.revalidate(receipt)
                try Task.checkCancellation()
                submitted = true
                switch try await graph.submitRename(intent, in: folder) {
                case .sourceChanged:
                    return await Self.retirePublication(receipt, in: history) ? .changed : .stoppedWithLocalRecord
                case .occupied:
                    let original: OneDrivePublicationState = rename.isFolder ? .originalFolderVisible : .originalFileVisible
                    guard try await graph.renameState(intent, in: folder, requiringCollision: true) == original else {
                        return .needsReview
                    }
                    return await Self.retirePublication(receipt, in: history) ? .nameInUse : .stoppedWithLocalRecord
                case .accepted:
                    let changed: OneDrivePublicationState = rename.isFolder ? .renamedFolderVisible : .renamedFileVisible
                    guard try await graph.renameState(intent, in: folder) == changed else { return .needsReview }
                    try Task.checkCancellation()
                    return await Self.retirePublication(receipt, in: history) ? .renamed : .renamedWithLocalRecord
                }
            } catch {
                if submitted { return .needsReview }
                guard await Self.retirePublication(receipt, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    public func moveFile(_ item: OneDriveItem, in expected: OneDrivePage, to receiver: OneDriveSession,
                         in destination: OneDrivePage, history: OneDrivePublicationHistory,
                         confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveMoveOutcome {
        try await moveItem(item, in: expected, to: receiver, in: destination, movingFolder: false, history: history, confirming: current)
    }

    public func moveEmptyFolder(_ item: OneDriveItem, in expected: OneDrivePage, to receiver: OneDriveSession,
                                in destination: OneDrivePage, history: OneDrivePublicationHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveMoveOutcome {
        try await moveItem(item, in: expected, to: receiver, in: destination, movingFolder: true, history: history, confirming: current)
    }

    private func moveItem(_ item: OneDriveItem, in expected: OneDrivePage, to receiver: OneDriveSession,
                          in destination: OneDrivePage, movingFolder: Bool, history: OneDrivePublicationHistory,
                          confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveMoveOutcome {
        let (graph, displayed) = try checkedPage(expected)
        let revision: OneDriveItemRevision
        if movingFolder {
            guard destination.canReceiveFolderMove(item, from: displayed),
                  let observed = displayed.items.first(where: { $0.id == item.id })?.entry.renameRevision, observed.isFolder
            else { throw OneDriveFailure.changesUnavailable }
            revision = observed
        } else {
            let (_, selected) = try checkedFile(item, in: displayed)
            guard destination.canReceiveFileMove(item, from: displayed), let observed = selected.renameRevision
            else { throw OneDriveFailure.changesUnavailable }
            revision = observed
        }
        guard receiver !== self else { throw OneDriveFailure.changesUnavailable }
        let intent = OneDrivePublicationIntent(account: graph.account, moving: revision, from: displayed.folder, to: destination.folder)
        try intent.validate()
        return try await run(deliveringSettlement: true) {
            try await receiver.receiveMove(intent, in: destination, history: history, confirming: current)
        }
    }

    private func receiveMove(_ intent: OneDrivePublicationIntent, in expected: OneDrivePage, history: OneDrivePublicationHistory,
                             confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveMoveOutcome {
        let (graph, displayed) = try checkedNewItem(intent.name, in: expected)
        guard let move = intent.move, intent.account == graph.account,
              intent.moveDestination(in: displayed.folder.connectionID) == displayed.folder else {
            throw OneDriveFailure.changed
        }
        return try await run(deliveringSettlement: true) {
            try await graph.checkMove(intent, in: displayed.folder)
            guard await current() else { throw OneDriveFailure.changed }
            let receipt = try await history.add(intent)
            var submitted = false
            do {
                try await graph.checkMove(intent, in: displayed.folder)
                try await history.revalidate(receipt)
                guard await current() else { throw OneDriveFailure.changed }
                try Task.checkCancellation()
                submitted = true
                switch try await graph.submitMove(intent, in: displayed.folder) {
                case .sourceChanged:
                    return await Self.retirePublication(receipt, in: history) ? .changed : .stoppedWithLocalRecord
                case .occupied:
                    guard try await graph.moveState(intent, in: displayed.folder, requiringCollision: true) == .moveSourceVisible else {
                        return .needsReview
                    }
                    return await Self.retirePublication(receipt, in: history) ? .nameInUse : .stoppedWithLocalRecord
                case .accepted:
                    guard try await graph.moveState(intent, in: displayed.folder) == move.visibleState else { return .needsReview }
                    try Task.checkCancellation()
                    return await Self.retirePublication(receipt, in: history) ? .moved : .movedWithLocalRecord
                }
            } catch {
                if submitted { return .needsReview }
                guard await Self.retirePublication(receipt, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    public func moveFileToRecycleBin(_ item: OneDriveItem, in expected: OneDrivePage, history: OneDrivePublicationHistory,
                                     confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> CloudFileTrashOutcome {
        try await moveItemToRecycleBin(item, in: expected, kind: nil, history: history, confirming: current)
    }

    public func moveFolderToRecycleBin(_ item: OneDriveItem, in expected: OneDrivePage, history: OneDrivePublicationHistory,
                                       confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> CloudFileTrashOutcome {
        try await moveItemToRecycleBin(item, in: expected, kind: .folder, history: history, confirming: current)
    }

    private func moveItemToRecycleBin(_ item: OneDriveItem, in expected: OneDrivePage, kind: OneDriveItemRevision.Kind?,
                                     history: OneDrivePublicationHistory,
                                     confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> CloudFileTrashOutcome {
        let (graph, displayed) = try checkedPage(expected)
        guard displayed.canCreateFolder else { throw OneDriveFailure.changesUnavailable }
        guard let selected = displayed.items.first(where: { $0.id == item.id }), selected.isFolder == (kind == .folder)
        else { throw OneDriveFailure.changed }
        if !selected.isFolder && !selected.canDownload { throw OneDriveFailure.unsupportedFile }
        guard selected.canRename, let source = selected.entry.renameRevision, source.kind == kind
        else { throw OneDriveFailure.changesUnavailable }
        let folder = displayed.folder
        let intent = OneDrivePublicationIntent(account: graph.account, trash: source, folder: folder)
        return try await run(deliveringSettlement: true) {
            try await graph.checkTrash(intent, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            let receipt = try await history.add(intent)
            var submitted = false
            do {
                try await graph.checkTrash(intent, in: folder)
                try await history.revalidate(receipt)
                guard await current() else { throw OneDriveFailure.changed }
                try Task.checkCancellation()
                submitted = true
                guard try await graph.submitTrash(intent, in: folder) else {
                    return await Self.retirePublication(receipt, in: history) ? .changed : .stoppedWithLocalRecord
                }
                guard try await graph.trashState(intent, in: folder) == .trashSourceAbsent else { return .needsReview }
                return .moved(localRecordRetained: await !Self.retirePublication(receipt, in: history))
            } catch {
                if submitted { return .needsReview }
                guard await Self.retirePublication(receipt, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    public func checkPublication(_ review: OneDrivePublicationReview, in expected: OneDrivePage, history: OneDrivePublicationHistory)
        async throws -> OneDrivePublicationState {
        let (graph, displayed) = try checkedPage(expected)
        guard graph.account == review.intent.account else { throw OneDriveFailure.changed }
        let receive = self.receive
        return try await run {
            let record = try await history.reserve(review)
            defer { withExtendedLifetime(record) {} }
            return try await graph.publicationState(review.intent, in: review.intent.location(in: displayed.folder.connectionID),
                receiving: receive)
        }
    }

    public func clearPublication(_ review: OneDrivePublicationReview, in expected: OneDrivePage, history: OneDrivePublicationHistory) async throws {
        let (graph, _) = try checkedPage(expected)
        guard graph.account == review.intent.account else { throw OneDriveFailure.changed }
        try await run {
            let record = try await history.reserve(review)
            try await history.retire(record)
        }
    }

    private func checkedPage(_ expected: OneDrivePage) throws -> (OneDriveGraph, OneDrivePage) {
        try Task.checkCancellation()
        guard let connection, connection.id == expected.folder.connectionID, let page, page.id == expected.id
        else { throw OneDriveFailure.changed }
        return (connection.graph, page)
    }

    private func checkedNewItem(_ name: String, in expected: OneDrivePage) throws -> (OneDriveGraph, OneDrivePage) {
        let (graph, displayed) = try checkedPage(expected)
        guard displayed.canCreateFolder else { throw OneDriveFailure.changesUnavailable }
        guard Self.acceptsName(name) else { throw FileOperationFailure.invalidRequest }
        guard !displayed.items.contains(where: { OneDrivePublicationIntent.matches(name, $0.name) }) else {
            throw OneDriveFailure.nameInUse
        }
        return (graph, displayed)
    }

    private static func retirePublication(_ record: OneDrivePublicationHistory.Reservation, in history: OneDrivePublicationHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(record); return true }
            catch { return false }
        }.value
    }

    public func readText(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> TextDocumentValue {
        let (graph, file) = try checkedFile(item, in: expected)
        let bytes = try await run { try await graph.read(file, in: expected.folder, atMost: Self.maximumTextBytes) }
        _ = try checkedFile(item, in: expected)
        do { return try TextDocumentValue.original(bytes) }
        catch { throw OneDriveFailure.unsupportedText }
    }

    public func readPreviewBytes(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> Data {
        let (graph, file) = try checkedFile(item, in: expected)
        guard item.canDownload else { throw OneDriveFailure.unsupportedFile }
        return try await run {
            try await graph.read(file, in: expected.folder, atMost: CloudDownloadProducer.maximumBufferedBytes)
        }
    }

    public func streamDownload(_ item: OneDriveItem, in expected: OneDrivePage,
                               consume: @escaping @Sendable (Data) async throws -> Void) async throws {
        let (graph, file) = try checkedFile(item, in: expected)
        guard item.canDownload else { throw OneDriveFailure.unsupportedFile }
        if file.witness != nil {
            let data = try await run {
                try await graph.read(file, in: expected.folder, atMost: CloudDownloadProducer.maximumBufferedBytes)
            }
            try await consume(data)
            return
        }
        let receive = self.receive
        try await run {
            try await graph.receiveCheckedFile(
                file,
                in: expected.folder,
                stagedDownload: file.stagedWitness != nil,
                receiving: receive,
                confirming: { !Task.isCancelled },
                progress: nil
            ) { chunk, _ in
                try await consume(chunk)
            }
        }
    }

    public func checkSharing(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> OneDriveSharingSummary {
        let (graph, displayed) = try checkedPage(expected)
        guard let selected = displayed.metadataSelection(item) else { throw OneDriveFailure.changed }
        let folder = displayed.folder
        let report = try await run { try await graph.checkSharing(of: selected, in: folder) }
        _ = try checkedPage(expected)
        return report
    }

    public func checkMediaDetails(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> OneDriveMediaDetails {
        let (graph, displayed) = try checkedPage(expected)
        guard let selected = displayed.metadataSelection(item), let kind = selected.mediaKind else {
            throw OneDriveFailure.changed
        }
        let report = try await run { try await graph.checkMediaDetails(of: selected, kind: kind, in: displayed.folder) }
        _ = try checkedPage(expected)
        return report
    }

    public func compareChecksum(_ item: OneDriveItem, in expected: OneDrivePage, to localURL: URL,
                                excluding cloudRoots: [URL], retaining access: any Sendable) async throws -> OneDriveChecksumComparison {
        let (graph, displayed) = try checkedPage(expected)
        guard let selection = displayed.metadataSelection(item), let witness = selection.witness else { throw OneDriveFailure.changed }
        let folder = displayed.folder
        let comparison = try await run {
            defer { withExtendedLifetime(access) {} }
            let check: @Sendable () throws -> Void = { try Task.checkCancellation() }
            let local = try await OneDriveChecksumComparison.localWork {
                try ResidentLocalFileSource.observe(localURL, maximumBytes: CloudDownloadProducer.maximumBufferedBytes,
                    excluding: cloudRoots, check: check)
            }
            try await graph.checkChecksumSelection(selection, in: folder)
            let result = try await OneDriveChecksumComparison.localWork { try witness.compare(local) }
            try await graph.checkChecksumSelection(selection, in: folder)
            try await OneDriveChecksumComparison.localWork {
                try local.withRegularFile(requiresUnquarantinedSource: false, check: check) { _ in }
            }
            return result
        }
        _ = try checkedPage(expected)
        return comparison
    }

    public func selectedBrowserAddress(for item: OneDriveItem, in expected: OneDrivePage) async throws -> URL {
        let (graph, displayed) = try checkedPage(expected)
        guard let selected = displayed.metadataSelection(item) else { throw OneDriveFailure.changed }
        let folder = displayed.folder
        let url = try await run { try await graph.selectedBrowserAddress(for: selected, in: folder) }
        _ = try checkedPage(expected)
        return url
    }

    public func validateTextSelection(_ item: OneDriveItem, in expected: OneDrivePage) async throws {
        let (graph, file) = try checkedFile(item, in: expected)
        guard let witness = file.witness, witness.length <= Self.maximumTextBytes else { throw OneDriveFailure.unsupportedFile }
        try await run { try await graph.checkSelectedItem(file, in: expected.folder) }
        _ = try checkedFile(item, in: expected)
    }

    public func readImage(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> CloudRasterSnapshot {
        guard item.canPreviewImage else { throw ArchiveImagePreviewFailure.invalidImage }
        let thumbnail = item.previewsProviderThumbnail
        let (graph, file) = try checkedFile(item, in: expected, allowingStaging: thumbnail)
        let snapshot = try await run {
            if thumbnail { return try await graph.readThumbnail(file, in: expected.folder) }
            let bytes = try await graph.read(file, in: expected.folder, atMost: CloudRasterSnapshot.maximumBytes)
            return try await CloudRasterSnapshot.decode(bytes, named: item.name)
        }
        _ = try checkedFile(item, in: expected, allowingStaging: thumbnail)
        return snapshot
    }

    public func prepareDownload(_ item: OneDriveItem, in expected: OneDrivePage, to destination: URL,
                                using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                retaining access: any Sendable, observing directorySelection: FileOperationSelection? = nil,
                                stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        try await prepareSelectedDownload(item, in: expected, to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            retaining: access, observing: directorySelection, earlier: nil, stagingIn: stateDirectory, receivedBytes: receivedBytes,
            confirming: current)
    }

    /// Save the exact edited sibling recorded by a replacement attempt. The
    /// selected local name is checked before reading any cloud contents.
    public func prepareRecordedDraftDownload(_ review: OneDrivePublicationReview, in expected: OneDrivePage,
        history: OneDrivePublicationHistory, to destination: URL, using operations: RecoverableFileOperations,
        chosenCloudRoots: [URL], retaining access: any Sendable,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (graph, displayed) = try checkedPage(expected)
        let intent = review.intent
        guard graph.account == intent.account, let draft = intent.draftReplacement else { throw OneDriveFailure.changed }
        let folder = intent.location(in: displayed.folder.connectionID)
        let name = destination.lastPathComponent
        let parent = destination.deletingLastPathComponent()
        let (directory, producer): (LocalFilePublicationDirectory, CloudDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) {
            let target = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalDownloadDestinations(target, names: [name], observing: nil)
            guard await current() else { throw OneDriveFailure.changed }
            let record = try await history.reserve(review)
            defer { withExtendedLifetime(record) {} }
            guard let contents = try await graph.replacementFileContents(draft.prepared, contents: draft.editedContents, in: folder)
            else { throw OneDriveFailure.changed }
            _ = try TextDocumentValue.original(contents)
            try await history.revalidate(record)
            guard await current() else { throw OneDriveFailure.changed }
            return (target, .init(body: contents, access: access))
        }
        return try await finishLocalDownload(in: directory, named: name, producer: producer, using: operations) {
            guard await current(), try checkedPage(expected).0.account == graph.account else { throw OneDriveFailure.changed }
        }
    }

    private struct EarlierDownload: Sendable {
        let version: OneDrivePriorVersion
        let current: OneDriveVersionMetadata
    }

    private func prepareSelectedDownload(_ item: OneDriveItem, in expected: OneDrivePage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection?, earlier: EarlierDownload?, stagingIn stateDirectory: URL?,
        receivedBytes: (@Sendable (Int, Int) async -> Void)?,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (graph, file) = try checkedFile(item, in: expected, allowingStaging: true)
        let stagedLength = if let earlier {
            earlier.version.requiresDownloadStaging ? earlier.version.byteCount.map { Int($0) } : nil
        } else { file.stagedWitness?.length }
        guard stagedLength == nil || stateDirectory != nil else { throw OneDriveFailure.downloadStagingUnavailable }
        let name = destination.lastPathComponent
        let parent = destination.deletingLastPathComponent()
        let (directory, producer): (LocalFilePublicationDirectory, CloudDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) { [receive] in
            let target = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalDownloadDestinations(target, names: [name], observing: directorySelection)
            guard await current() else { throw FileOperationFailure.sourceChanged }
            if let earlier {
                try await graph.checkPriorVersion(earlier.version, current: earlier.current, of: file, in: expected.folder)
                guard await current() else { throw FileOperationFailure.sourceChanged }
            }
            if let stagedLength, let stateDirectory {
                let spool = try await ProviderTransferSpool.openOneDriveDownload(in: stateDirectory, expectedBytes: stagedLength)
                do {
                    if let earlier {
                        try await graph.receivePriorVersion(earlier.version, of: file, length: stagedLength, into: spool,
                            receiving: receive, confirming: current, progress: receivedBytes)
                        try await graph.checkPriorVersion(earlier.version, current: earlier.current, of: file, in: expected.folder)
                    } else {
                        try await graph.receiveFile(file, in: expected.folder, into: spool, receiving: receive,
                            confirming: current, progress: receivedBytes)
                    }
                    return (target, .init(staged: try await spool.seal(expectedSHA256: nil), access: access))
                } catch {
                    await spool.closeAndDrain()
                    throw error
                }
            }
            let contents: Data
            if let earlier {
                contents = try await graph.readPriorVersion(earlier.version, of: file, upTo: CloudDownloadProducer.maximumBufferedBytes)
                try await graph.checkPriorVersion(earlier.version, current: earlier.current, of: file, in: expected.folder)
            } else {
                contents = try await graph.read(file, in: expected.folder, atMost: CloudDownloadProducer.maximumBufferedBytes)
            }
            return (target, .init(body: contents, access: access))
        }
        func validate() async throws {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            _ = try checkedFile(item, in: expected, allowingStaging: true)
        }
        return try await finishLocalDownload(in: directory, named: name, producer: producer, using: operations, validating: validate)
    }

    private func finishLocalDownload(in directory: LocalFilePublicationDirectory, named name: String,
        producer: CloudDownloadProducer, using operations: RecoverableFileOperations,
        validating validate: () async throws -> Void) async throws -> ReceivedFilePlan {
        let plan: ReceivedFilePlan
        do {
            try await validate()
            plan = try await operations.prepareLocalDownload(directory, name: name) { check in
                try check()
                return producer
            }
        } catch {
            await producer.closeAndDrain()
            throw error
        }
        do {
            try await validate()
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }

    public func inspectFolderDownload(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> OneDriveFolderDownload {
        let (graph, displayed) = try checkedPage(expected)
        guard let folder = displayed.folderDownloadSource(item) else { throw OneDriveFailure.folderDownloadUnavailable }
        let snapshot = try await run { try await graph.captureFolderDownload(folder) }
        _ = try checkedPage(expected)
        return .init(pageID: displayed.id, itemID: item.id, snapshot: snapshot)
    }

    public func nextcloudFolderCopySource(_ item: OneDriveItem, in expected: OneDrivePage, to destination: WebDAVFolderPage)
        async throws -> NextcloudIncomingFolderCopy {
        guard destination.canCreateFolder, destination.canCreateFileCopy else { throw OneDriveFailure.folderPaneCopyUnavailable }
        let (displayed, original, files) = try await paneFolder(item, in: expected)
        guard CloudUploadGroup.valid(files, minimum: 0, acceptsName: WebDAVFolderIntent.validName, matches: WebDAVFolderIntent.matchesName)
        else { throw OneDriveFailure.folderPaneCopyUnavailable }
        return .init(provider: .oneDrive, destinationPage: destination.id, files: files, recheck: { [self] member, deadline, current in
            try await checkedPaneFolderSource(original, in: displayed, member: member, before: deadline, confirming: current)
        }, name: original.name)
    }

    public func googleDriveCopySource(_ item: OneDriveItem, in expected: OneDrivePage, to destination: GoogleDriveFolderPage,
        into child: GoogleDriveSelectedItem? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveGoogleDriveCopy {
        guard destination.canReceiveConnectedCopy, !expected.isIncomplete, expected.folder.nameSearch == nil,
              child.map({ !item.isFolder && destination.allowsConnectedDropIntoFolder($0) }) != false, await current()
        else { throw OneDriveFailure.changed }
        if item.isFolder {
            let (displayed, original, files) = try await paneFolder(item, in: expected, maximumSubfolderDepth: 1)
            let snapshot = original.snapshot
            let subfolders = snapshot.folders.dropFirst().map { folder in
                OneDriveGoogleDriveCopy.Subfolder(name: folder.location.name,
                    files: files.filter { snapshot.files[$0.source].parent == folder })
            }
            guard subfolders.count <= 4, files.count <= CloudUploadGroupReport.maximumFiles,
                  subfolders.allSatisfy({ GoogleDriveCopyHistory.validName($0.name) }),
                  destination.canReceiveConnectedFolderCopy(withSubfolders: !subfolders.isEmpty),
                  await current() else { throw OneDriveFailure.folderPaneCopyUnavailable }
            let nested = Set(subfolders.flatMap(\.files).map(\.source))
            let folders = [files.filter { !nested.contains($0.source) }] + subfolders.map(\.files)
            guard folders.allSatisfy({ members in
                CloudUploadGroup.valid(members, minimum: 0, acceptsName: GoogleDriveCopyHistory.validName,
                    matches: { $0.utf8.elementsEqual($1.utf8) })
            }) else { throw OneDriveFailure.folderPaneCopyUnavailable }
            _ = try checkedPage(expected)
            return .init(destinationPage: destination.id, destinationItem: nil, name: original.name, isFolder: true,
                files: files, subfolders: subfolders,
                check: { [self] member, deadline, present in
                    try await checkedPaneFolderSource(original, in: displayed, member: member, before: deadline,
                        maximumSubfolderDepth: 1, confirming: present)
                })
        }
        let (_, file) = try checkedFile(item, in: expected)
        guard file.canDuplicateData, let witness = file.witness else { throw OneDriveFailure.unsupportedFile }
        try await revalidateCopySource(item, in: expected, requiringUnshared: true)
        guard await current() else { throw OneDriveFailure.changed }
        _ = try checkedFile(item, in: expected)
        return .init(destinationPage: destination.id, destinationItem: child?.id, name: item.name, isFolder: false,
            files: [.init(name: item.name, bytes: witness.length, source: 0)], subfolders: [], check: { [self] member, deadline, present in
                try Task.checkCancellation()
                guard await present(), .now < deadline else { throw OneDriveFailure.changed }
                if let member {
                    guard member == 0 else { throw OneDriveFailure.changed }
                    let bytes = try await readCopySource(item, in: expected, maximum: OneDriveUploadSelection.maximumBytes,
                        requiringUnshared: true)
                    guard await present(), .now < deadline else { throw OneDriveFailure.changed }
                    return bytes
                }
                try await revalidateCopySource(item, in: expected, requiringUnshared: true)
                guard await present(), .now < deadline else { throw OneDriveFailure.changed }
                return nil
            })
    }

    public func oneDriveFolderPaneCopySource(_ item: OneDriveItem, in expected: OneDrivePage, to destination: OneDrivePage)
        async throws -> OneDriveFolderPaneCopy {
        guard destination.canReceiveFolderCopy(item, from: expected) else { throw OneDriveFailure.folderPaneCopyUnavailable }
        let (displayed, original, files) = try await paneFolder(item, in: expected)
        try Self.validateFolderCopyFiles(files)
        return .init(session: self, page: displayed, selected: item, original: original, files: files,
            destinationPage: destination.id, purpose: .betweenPanes)
    }

    public func prepareFolderDuplicate(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> OneDriveFolderPaneCopy {
        guard expected.canDuplicateFolder(item) else { throw OneDriveFailure.folderPaneCopyUnavailable }
        let (displayed, original, files) = try await paneFolder(item, in: expected)
        try Self.validateFolderCopyFiles(files)
        let (graph, _) = try checkedPage(expected)
        // Keep the source reader independent of the publishing session's one
        // pending request while retaining the exact displayed page identity.
        let reader = OneDriveSession(send: send, receive: receive, graph: graph, page: displayed)
        return .init(session: reader, page: displayed, selected: item, original: original, files: files,
            destinationPage: displayed.id, purpose: .duplicate)
    }

    private static func validateFolderCopyFiles(_ files: [CloudUploadGroup.File<Int>]) throws {
        guard files.allSatisfy({ $0.bytes >= 0 }), CloudUploadGroup.valid(files, minimum: 0,
                acceptsName: OneDrivePublicationIntent.validName, matches: OneDrivePublicationIntent.matches)
        else { throw OneDriveFailure.folderPaneCopyUnavailable }
    }

    private func paneFolder(_ item: OneDriveItem, in expected: OneDrivePage, maximumSubfolderDepth: Int = 0)
        async throws -> (OneDrivePage, OneDriveFolderDownload, [CloudUploadGroup.File<Int>]) {
        let (graph, displayed) = try checkedPage(expected)
        guard let folder = displayed.folderDownloadSource(item)
        else { throw OneDriveFailure.folderDownloadUnavailable }
        let snapshot = try await run { try await graph.captureFolderDownload(folder, maximumSubfolderDepth: maximumSubfolderDepth) }
        _ = try checkedPage(expected)
        let files = snapshot.files.enumerated().compactMap { (index, file) -> CloudUploadGroup.File<Int>? in
            guard let witness = file.entry.witness else { return nil }
            return .init(name: file.entry.name, bytes: witness.length, source: index)
        }
        guard files.count == snapshot.files.count else { throw OneDriveFailure.folderPaneCopyUnavailable }
        let original = OneDriveFolderDownload(pageID: displayed.id, itemID: item.id, snapshot: snapshot)
        return (displayed, original, files)
    }

    func checkedPaneFolderSource(_ original: OneDriveFolderDownload, in expected: OneDrivePage, member: Int?,
        before deadline: ContinuousClock.Instant, maximumSubfolderDepth: Int = 0,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data? {
        let (graph, displayed) = try checkedPage(expected)
        let snapshot = original.snapshot
        guard original.pageID == displayed.id,
              let item = displayed.items.first(where: { $0.id == original.itemID }),
              let folder = displayed.folderDownloadSource(item), folder == snapshot.folders.first,
              member.map({ snapshot.files.indices.contains($0) }) != false else { throw OneDriveFailure.changed }
        let data: Data? = try await run {
            func recheck() async throws {
                try Task.checkCancellation()
                guard await current(), ContinuousClock.now < deadline else { throw OneDriveFailure.changed }
                let fresh = try await graph.captureFolderDownload(folder, deadline: deadline, maximumSubfolderDepth: maximumSubfolderDepth)
                guard snapshot.matches(fresh), await current(), ContinuousClock.now < deadline else { throw OneDriveFailure.changed }
            }
            try await recheck()
            guard let member else { return nil }
            let file = snapshot.files[member]
            let bytes = try await graph.read(file.entry, in: file.parent.location, atMost: CloudUploadGroupReport.maximumFileBytes,
                downloadFolderRevision: file.parent.revision)
            try await recheck()
            return bytes
        }
        _ = try checkedPage(expected)
        return data
    }

    public func prepareFolderDownload(_ download: OneDriveFolderDownload, in expected: OneDrivePage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection? = nil,
        progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedDirectoryPlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (graph, displayed) = try checkedPage(expected)
        guard download.pageID == displayed.id, let item = displayed.items.first(where: { $0.id == download.itemID }),
              let source = displayed.folderDownloadSource(item), source == download.snapshot.folders.first
        else { throw OneDriveFailure.changed }
        let name = destination.lastPathComponent
        let (target, producer): (LocalFilePublicationDirectory, CloudFolderDownloadProducer) = try await run {
            let directory = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
                chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalFolderDownload(directory, name: name,
                longestPathBytes: download.snapshot.manifest.longestPathBytes, observing: directorySelection)
            let deadline = ContinuousClock.now + .seconds(60)
            func checkInventory() async throws {
                guard await current() else { throw FileOperationFailure.sourceChanged }
                let observed = try await graph.captureFolderDownload(source, deadline: deadline)
                guard download.snapshot.matches(observed) else { throw OneDriveFailure.changed }
            }
            try await checkInventory()
            var contents: [CloudDownloadProducer] = []
            for (index, file) in download.snapshot.files.enumerated() {
                guard await current() else { throw FileOperationFailure.sourceChanged }
                guard ContinuousClock.now < deadline else { throw OneDriveFailure.unavailable }
                let body = try await graph.read(file.entry, in: file.parent.location, atMost: CloudDownloadProducer.maximumBufferedBytes,
                    downloadFolderRevision: file.parent.revision)
                contents.append(.init(body: body, access: access))
                await progress?(index + 1)
            }
            try await checkInventory()
            return (directory, .init(manifest: download.snapshot.manifest, contents: contents, access: access))
        }
        guard await current() else { throw FileOperationFailure.sourceChanged }
        _ = try checkedPage(expected)
        let plan = try await operations.prepareLocalFolderDownload(target, name: name) { check in
            try check()
            return producer
        }
        do {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            _ = try checkedPage(expected)
            return plan
        } catch {
            await operations.discardUnusedReceivedDirectory(plan)
            throw error
        }
    }

    private func checkedFile(_ item: OneDriveItem, in expected: OneDrivePage, allowingStaging: Bool = false)
        throws -> (OneDriveGraph, OneDriveGraph.Item) {
        try Task.checkCancellation()
        guard let connection, connection.id == expected.folder.connectionID, let page, page.id == expected.id,
              let selected = page.items.first(where: { $0.id == item.id }), !selected.isFolder else { throw OneDriveFailure.changed }
        guard selected.canDownload || allowingStaging && selected.requiresDownloadStaging else { throw OneDriveFailure.unsupportedFile }
        return (connection.graph, selected.entry)
    }

    public func disconnect() async {
        let stopping = slot.invalidate()
        let coordinator = tokenCoordinator
        tokenCoordinator = nil
        connection = nil
        page = nil
        unsavedSignIn = nil
        await coordinator?.cancel()
        await stopping?.drain()
        slot.finishDrain(stopping)
    }

    private func run<Value: Sendable>(deliveringSettlement: Bool = false,
        discarding dispose: @Sendable (Value) async -> Void = { _ in },
        _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let lease = try slot.start(busyError: OneDriveFailure.busy, work)
        defer { slot.finish(id: lease.id) }
        let result = try await ProviderSessionSlot.awaitTask(lease.task, deliveringSettlement: deliveringSettlement)
        do {
            guard lease.expectedGeneration == slot.generation else { throw OneDriveFailure.changed }
            return result
        } catch {
            await dispose(result)
            throw error
        }
    }
}

