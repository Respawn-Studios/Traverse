import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
import ExplorerCore
import FileOperations
import Foundation

/// The same signed route may reopen in its original tab. The key secret and

@_spi(ApplicationOwnership)
public actor S3BucketSession {
    public nonisolated let allowsServerChanges: Bool
    public nonisolated let allowsCloudflareNewFiles: Bool
    public nonisolated let allowsArchiveRestores: Bool
    public nonisolated let allowsR2OriginalTextSave: Bool
    let allowsScalewaySingleFileCreation: Bool
    public nonisolated let allowsAWSVersionPromotion: Bool
    public nonisolated let allowsAWSOriginalTextSave: Bool
    public static let maximumTextBytes = 64 << 10
    public static let maximumAmazonDownloadBytes = 64 << 20
    public static let maximumCloudflareUploadBytes = S3UploadSource.maximumSingleFileBytes
    public static let maximumScalewayUploadBytes = S3UploadSource.maximumSingleFileBytes
    public static func acceptsUploadName(_ name: String) -> Bool { S3UploadIntent.acceptsName(name) }
    public static func acceptsDraftName(_ name: String, differingFrom original: String) -> Bool {
        acceptsUploadName(name) && !S3UploadIntent.namesMatch(name, original)
    }

    public static func acceptsNameSearch(_ name: String) -> Bool { filenameQuery(name) != nil }

    static func filenameQuery(_ input: String) -> String? {
        guard input.utf8.count <= 256, !input.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed.contains("/") ? nil : trimmed
    }

    let send: S3BucketClient.Transport
    let receive: S3BucketClient.Stream
    var client: S3BucketClient?
    var page: S3BucketPage?
    var slot = ProviderSessionSlot()
    var offeredEarlierTextPromotion: UUID?

    private init(client: S3BucketClient, page: S3BucketPage, allowingServerChanges: Bool, allowingCloudflareNewFiles: Bool,
        allowingArchiveRestores: Bool, allowingR2OriginalTextSave: Bool) {
        allowsServerChanges = allowingServerChanges
        allowsCloudflareNewFiles = allowingCloudflareNewFiles
        allowsArchiveRestores = allowingArchiveRestores
        allowsR2OriginalTextSave = allowingR2OriginalTextSave
        allowsScalewaySingleFileCreation = false
        allowsAWSVersionPromotion = false
        allowsAWSOriginalTextSave = false
        send = client.send
        receive = client.receive
        self.client = client
        self.page = page
    }

    public init(allowingServerChanges: Bool = true, allowingCloudflareNewFiles: Bool = false, allowingArchiveRestores: Bool = false,
                allowingR2OriginalTextSave: Bool = false, allowingScalewaySingleFileCreation: Bool = false,
                allowingAWSVersionPromotion: Bool = false, allowingAWSOriginalTextSave: Bool = false) {
        allowsServerChanges = allowingServerChanges
        allowsCloudflareNewFiles = allowingServerChanges && allowingCloudflareNewFiles
        allowsArchiveRestores = allowingServerChanges && allowingArchiveRestores
        #if DEBUG
        let observesR2Metadata = allowingServerChanges && allowingR2OriginalTextSave
        allowsScalewaySingleFileCreation = allowingServerChanges && allowingScalewaySingleFileCreation
        allowsAWSVersionPromotion = allowingServerChanges && allowingAWSVersionPromotion
        allowsAWSOriginalTextSave = allowingServerChanges && allowingAWSOriginalTextSave
        #else
        let observesR2Metadata = false
        allowsScalewaySingleFileCreation = false
        allowsAWSVersionPromotion = false
        allowsAWSOriginalTextSave = false
        #endif
        allowsR2OriginalTextSave = observesR2Metadata
        let transport = BoundedProviderHTTPS()
        let streaming = BoundedProviderHTTPS(resourceTimeout: 180)
        send = { request, limit, staged, projection in
            do {
                let reading: Set<Int>
                if projection == .configurationAbsence { reading = [200, 404] }
                else if projection == .awsOriginalTextWrite { reading = [200, 404, 409, 412] }
                else if request.httpMethod == "HEAD" { reading = [] }
                else if request.httpMethod == "POST", let url = request.url,
                    URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "restore" }) == true {
                    reading = [200, 202]
                } else { reading = [200] }
                let connection = (staged != nil || request.httpMethod == "PUT") ? streaming : transport
                var headers = S3BucketClient.replyHeaders
                if observesR2Metadata { headers += S3BucketClient.r2MetadataHeaders }
                if projection == .earlierTextMetadata || projection == .awsOriginalTextMetadata {
                    headers += S3EarlierTextPromotionEligibility.headers
                }
                if projection == .awsOriginalTextMetadata { headers.append(S3AWSOriginalTextSaveIntent.markerHeader) }
                if projection == .awsOriginalTextWrite { headers.append("x-amz-server-side-encryption") }
                return try await connection.send(request, reading: reading, limit: limit, headers: headers,
                    observingHeaderNames: observesR2Metadata || projection == .earlierTextMetadata || projection == .awsOriginalTextMetadata,
                    delegate: staged)
            } catch let failure as BoundedProviderHTTPS.Failure {
                throw Self.transportFailure(failure)
            }
        }
        receive = { request, length, verify, consume in
            do {
                try await streaming.receive(request, exactly: length, chunkBytes: ProviderTransferSpool.chunkBytes,
                    headers: S3BucketClient.replyHeaders, verify: verify, consume: consume)
            } catch let failure as BoundedProviderHTTPS.Failure { throw Self.transportFailure(failure) }
        }
    }

    #if DEBUG
    @_spi(Qualification)
    public init(allowingServerChanges: Bool = true, allowingCloudflareNewFiles: Bool = false,
                allowingArchiveRestores: Bool = false, allowingR2OriginalTextSave: Bool = false,
                allowingScalewaySingleFileCreation: Bool = false, allowingAWSVersionPromotion: Bool = false,
                allowingAWSOriginalTextSave: Bool = false,
                generatedRequest: @escaping @Sendable (URLRequest, Int) async throws -> (Int, Data, [String: String])) {
        allowsServerChanges = allowingServerChanges
        allowsCloudflareNewFiles = allowingServerChanges && allowingCloudflareNewFiles
        allowsArchiveRestores = allowingServerChanges && allowingArchiveRestores
        allowsScalewaySingleFileCreation = allowingServerChanges && allowingScalewaySingleFileCreation
        let observesR2Metadata = allowingServerChanges && allowingR2OriginalTextSave
        allowsR2OriginalTextSave = observesR2Metadata
        allowsAWSVersionPromotion = allowingServerChanges && allowingAWSVersionPromotion
        allowsAWSOriginalTextSave = allowingServerChanges && allowingAWSOriginalTextSave
        send = { request, limit, _, projection in
            let (status, body, headers) = try await generatedRequest(request, limit)
            guard body.count <= limit else { throw S3Failure.responseLimit }
            let observedNames = observesR2Metadata || projection == .earlierTextMetadata || projection == .awsOriginalTextMetadata
                ? BoundedProviderHTTPS.checkedHeaderNames(Array(headers.keys)) : nil
            return .init(status: status, headers: headers, body: body, observedHeaderNames: observedNames)
        }
        receive = { request, length, verify, consume in
            let (status, body, headers) = try await generatedRequest(request, length)
            try verify(.init(status: status, headers: headers))
            guard body.count == length else { throw S3Failure.changed }
            for offset in stride(from: 0, to: length, by: ProviderTransferSpool.chunkBytes) {
                try Task.checkCancellation()
                try await consume(body.subdata(in: offset..<min(length, offset + ProviderTransferSpool.chunkBytes)), offset)
            }
        }
    }
    #endif

    public func discoverAmazonBuckets(region text: String, using access: S3AccessKey) async throws -> S3BucketCatalog {
        guard client == nil, page == nil else { throw S3Failure.busy }
        let region = try S3BucketTarget.signingRegion(text, for: .amazon)
        let host = S3BucketTarget.amazonHost(in: region)
        var route = URLComponents()
        route.scheme = "https"
        route.host = host
        route.path = "/"
        route.queryItems = [.init(name: "bucket-region", value: region),
                            .init(name: "max-buckets", value: String(S3BucketCatalog.maximumRows))]
        guard let url = route.url else { throw S3Failure.invalidEndpoint }
        return try await run { [send] in
            let request = try S3SignatureV4.sign("GET", url: url, host: host, region: region, access: access,
                                                      headers: ["accept-encoding": "identity"], now: Date())
            let reply = try await send(request, S3BucketCatalog.maximumBytes, nil, .ordinary)
            guard reply.status == 200 else { throw S3Failure.status(reply.status) }
            return try S3BucketCatalog.decode(reply.body, in: region)
        }
    }

    static func transportFailure(_ failure: BoundedProviderHTTPS.Failure) -> S3Failure {
        switch failure {
        case .invalidAddress: .invalidEndpoint
        case .unexpectedReply: .unexpectedReply
        case .responseLimit: .responseLimit
        case .unavailable: .unavailable
        }
    }

    public func connect(to target: S3BucketTarget, using access: S3AccessKey, matching expected: S3ReconnectIdentity? = nil,
                        permittingNewObjects: Bool = true,
                        permittingArchiveRestoreRequests: Bool = false, permittingR2OriginalTextSave: Bool = false,
                        permittingAWSVersionPromotion: Bool = false, permittingAWSOriginalTextSave: Bool = false)
        async throws -> S3BucketPage {
        guard client == nil else { throw S3Failure.changed }
        let permitsNewObjects = permittingNewObjects && (target.expectedBucketOwner != nil || target.allowsCloudflareNewFiles)
        guard allowsServerChanges || !permitsNewObjects,
              allowsCloudflareNewFiles || !target.allowsCloudflareNewFiles else { throw S3Failure.uploadUnavailable }
        guard !permittingArchiveRestoreRequests || permitsNewObjects && allowsArchiveRestores
                && target.service == .amazon && target.expectedBucketOwner != nil
        else { throw S3Failure.archiveRestoreUnavailable }
        guard !permittingR2OriginalTextSave || allowsR2OriginalTextSave && target.service == .cloudflare
        else { throw R2OriginalTextSaveFailure.unavailable }
        guard !permittingAWSVersionPromotion
                || expected == nil && allowsAWSVersionPromotion && permitsNewObjects && target.service == .amazon
                    && target.expectedBucketOwner != nil
        else { throw S3EarlierTextPromotionFailure.unavailable }
        guard !permittingAWSOriginalTextSave
                || expected == nil && !permittingAWSVersionPromotion && allowsAWSOriginalTextSave
                    && permitsNewObjects && target.service == .amazon && target.expectedBucketOwner != nil
        else { throw S3AWSOriginalTextSaveFailure.unavailable }
        let connected = S3BucketClient(target: target, access: access, permitsNewObjects: permitsNewObjects,
            allowsArchiveRestoreRequests: permittingArchiveRestoreRequests, send: send, receive: receive,
            permitsR2OriginalTextSave: permittingR2OriginalTextSave, permitsAWSVersionPromotion: permittingAWSVersionPromotion,
            permitsAWSOriginalTextSave: permittingAWSOriginalTextSave)
        if let expected {
            guard target == expected.target, permitsNewObjects == expected.permitsNewObjects else { throw S3Failure.changed }
            guard connected.reconnectIdentity == expected else { throw S3Failure.reconnectKeyChanged }
        }
        let first = try await run { try await connected.list(connected.root) }
        client = connected
        page = first
        return first
    }

    public func rememberReadOnlyConnection(_ page: S3BucketPage, in vault: S3SavedConnection, nickname: String?)
        async throws -> S3SavedConnection.SavedShortcut {
        guard let client, !client.permitsNewObjects, client.scalewayProject?.permitsFileCreation != true
        else { throw S3Failure.changed }
        return try await rememberConnection(page, in: vault, nickname: nickname, addingConnection: false)
    }

    public func rememberConnection(_ page: S3BucketPage, in vault: S3SavedConnection, nickname: String?, addingConnection: Bool = true)
        async throws -> S3SavedConnection.SavedShortcut {
        guard let client, self.page?.id == page.id, page.folder.isRoot else { throw S3Failure.changed }
        guard !client.permitsR2OriginalTextSave else { throw R2OriginalTextSaveFailure.unavailable }
        guard !client.permitsAWSVersionPromotion else { throw S3EarlierTextPromotionFailure.unavailable }
        guard !client.permitsAWSOriginalTextSave else { throw S3AWSOriginalTextSaveFailure.unavailable }
        return try await run(deliveringSettlement: true) {
            try await vault.remember(.init(target: client.target, key: client.access, permitsNewObjects: client.permitsNewObjects,
                                           scalewayProject: client.scalewayProject),
                                     nickname: nickname, addingConnection: addingConnection)
        }
    }

    public func connectSaved(_ shortcut: S3SavedConnection.SavedShortcut, from vault: S3SavedConnection,
                             allowingScalewayProject: Bool = false) async throws -> S3BucketPage {
        guard client == nil, page == nil else { throw S3Failure.changed }
        let (connected, first) = try await run { [send, receive, allowsServerChanges, allowsCloudflareNewFiles, allowsScalewaySingleFileCreation] in
            let grant = try await vault.load(matching: shortcut)
            guard allowsServerChanges || !grant.permitsNewObjects,
                  allowsCloudflareNewFiles || !grant.target.allowsCloudflareNewFiles,
                  grant.scalewayProject == nil || allowingScalewayProject,
                  grant.scalewayProject?.permitsFileCreation != true || allowsScalewaySingleFileCreation
            else { throw S3Failure.uploadUnavailable }
            let client = S3BucketClient(target: grant.target, access: grant.key, permitsNewObjects: grant.permitsNewObjects,
                allowsArchiveRestoreRequests: false, send: send, receive: receive, scalewayProject: grant.scalewayProject)
            if grant.scalewayProject != nil { try await client.checkScalewayProjectAccess() }
            let listing = try await client.list(client.root)
            guard try await vault.matches(shortcut) else { throw S3Failure.savedConnectionMissing }
            return (client, listing)
        }
        client = connected
        page = first
        return first
    }

    /// Inquires on one configured bucket prefix without opening a session.
    public func testConnection(to target: S3BucketTarget, using access: S3AccessKey) async throws {
        guard client == nil, page == nil else { throw S3Failure.changed }
        guard allowsCloudflareNewFiles || !target.allowsCloudflareNewFiles else { throw S3Failure.uploadUnavailable }
        let probe = S3BucketClient(target: target, access: access, permitsNewObjects: false,
            allowsArchiveRestoreRequests: false, send: send, receive: receive)
        try await run { try await probe.checkListAccess() }
    }

    public func list(_ folder: S3BucketLocation) async throws -> S3BucketPage {
        guard let client, client.root.connectionID == folder.connectionID else { throw S3Failure.changed }
        let result = try await run {
            if let query = folder.nameSearch {
                let scope = S3BucketLocation(connectionID: folder.connectionID, bucketName: folder.bucketName,
                    service: folder.service, components: folder.components)
                return try await client.findNames(query, under: scope)
            }
            return try await client.list(folder)
        }
        page = result
        return result
    }

    public func findNames(_ query: String, in expected: S3BucketPage,
                          confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> S3BucketPage {
        guard let client, let displayed = page, displayed.id == expected.id, displayed.folder.nameSearch == nil
        else { throw S3Failure.changed }
        let results = try await run {
            guard await current() else { throw S3Failure.changed }
            let results = try await client.findNames(query, under: displayed.folder)
            guard await current() else { throw S3Failure.changed }
            return results
        }
        guard page?.id == expected.id else { throw S3Failure.changed }
        page = results
        return results
    }

    public func openContainingFolder(_ item: S3BucketItem, in expected: S3BucketPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> (page: S3BucketPage, selectedID: UUID) {
        guard let client, let displayed = page, displayed.id == expected.id, displayed.folder.nameSearch != nil,
              let selected = displayed.items.first(where: { $0.id == item.id }), let match = selected.searchMatch
        else { throw S3Failure.changed }
        let opened = try await run {
            guard await current() else { throw S3Failure.changed }
            let parent = try await client.list(match.parent)
            guard let exact = parent.items.first(where: { match.matches($0, byteCount: selected.byteCount) }),
                  await current() else { throw S3Failure.changed }
            return (page: parent, selectedID: exact.id)
        }
        guard page?.id == expected.id else { throw S3Failure.changed }
        page = opened.page
        return opened
    }

    public func open(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> S3BucketPage {
        guard page?.id == expected.id, let folder = page?.items.first(where: { $0.id == item.id })?.folder else {
            throw S3Failure.changed
        }
        return try await list(folder)
    }

    public func openFolderInNewTab(_ item: S3BucketItem?, in expected: S3BucketPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> (session: S3BucketSession, page: S3BucketPage, selectedID: UUID?) {
        guard let client, let page, page.id == expected.id, client.scalewayProject == nil else { throw S3Failure.changed }
        let listed: S3BucketItem?, folder: S3BucketLocation
        if let item {
            guard let row = page.items.first(where: { $0.id == item.id }), let target = row.folderToOpenInNewTab,
                  (page.folder.nameSearch != nil) == (row.searchMatch != nil),
                  target.connectionID == page.folder.connectionID else { throw S3Failure.changed }
            listed = row; folder = target
        } else {
            guard page.canOpenCurrentFolderInNewTab else { throw S3Failure.changed }
            listed = nil; folder = page.folder
        }
        let branch = S3BucketClient(target: client.target, access: client.access,
            permitsNewObjects: client.permitsNewObjects, allowsArchiveRestoreRequests: client.allowsArchiveRestoreRequests,
            send: client.send, receive: client.receive)
        let location = S3BucketLocation(connectionID: branch.root.connectionID, bucketName: branch.root.bucketName,
                                        service: branch.root.service, components: folder.components)
        let (opened, selectedID): (S3BucketPage, UUID?) = try await run {
            guard await current() else { throw S3Failure.changed }
            let listing = try await branch.list(location)
            guard (listed == nil ? listing.canOpenCurrentFolderInNewTab : listing.hasObjectsInPrefix),
                  await current() else { throw S3Failure.changed }
            guard let listed, let match = listed.searchMatch else { return (listing, nil) }
            guard let exact = listing.items.first(where: { match.matches($0, byteCount: listed.byteCount) })
            else { throw S3Failure.changed }
            return (listing, exact.id)
        }
        try Task.checkCancellation()
        guard self.page?.id == page.id, page.permitsFolderTab(opened, for: item, selecting: selectedID) else { throw S3Failure.changed }
        return (.init(client: branch, page: opened, allowingServerChanges: allowsServerChanges,
            allowingCloudflareNewFiles: allowsCloudflareNewFiles, allowingArchiveRestores: allowsArchiveRestores,
            allowingR2OriginalTextSave: allowsR2OriginalTextSave), opened, selectedID)
    }

    public func readText(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> TextDocumentValue {
        let (client, selected) = try checkedObject(item, in: expected)
        let bytes = try await run { try await client.read(selected, within: Self.maximumTextBytes) }
        _ = try checkedObject(item, in: expected)
        do { return try TextDocumentValue.original(bytes) }
        catch { throw S3Failure.unsupportedText }
    }

    public func readTextForComparison(_ item: S3BucketItem, in expected: S3BucketPage,
                                      matching previous: S3TextComparisonSnapshot? = nil) async throws -> S3TextComparisonSnapshot {
        let (client, selected) = try checkedObject(item, in: expected)
        if let previous {
            guard previous.page == expected.id, previous.item == selected.id else { throw S3Failure.changed }
        }
        let (bytes, version) = try await run {
            try await client.readWithVersion(selected, within: Self.maximumTextBytes, requiring: previous?.version)
        }
        _ = try checkedObject(item, in: expected)
        do { return try .init(contents: TextDocumentValue.original(bytes), page: expected.id, item: selected.id, version: version) }
        catch { throw S3Failure.unsupportedText }
    }

    public func validateTextComparison(_ snapshot: S3TextComparisonSnapshot, item: S3BucketItem, in expected: S3BucketPage) async throws {
        let (client, selected) = try checkedObject(item, in: expected)
        guard snapshot.page == expected.id, snapshot.item == selected.id else { throw S3Failure.changed }
        try await run {
            guard try await client.observeVersion(selected, within: Self.maximumTextBytes).version == snapshot.version
            else { throw S3Failure.changed }
        }
        _ = try checkedObject(item, in: expected)
    }

    public func readEditorDraft(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> S3EditorDraft {
        let snapshot = try await readTextForComparison(item, in: expected)
        let (_, selected) = try checkedObject(item, in: expected)
        return .init(contents: snapshot.contents, item: selected, version: snapshot.version,
            folder: expected.folder, account: expected.reconnectIdentity)
    }

    public func readDraftOriginal(_ original: S3EditorDraft, in expected: S3BucketPage) async throws -> TextDocumentValue {
        let (client, selected) = try checkedDraft(original, in: expected)
        let bytes = try await run {
            try await client.readWithVersion(selected, within: Self.maximumTextBytes, requiring: original.version).bytes
        }
        _ = try checkedDraft(original, in: expected)
        guard bytes == original.contents.encoded else { throw S3Failure.changed }
        return original.contents
    }

    public func versionHistory(for item: S3BucketItem, in expected: S3BucketPage) async throws -> S3VersionHistory {
        let (client, selected) = try checkedObject(item, in: expected)
        switch client.target.service {
        case .backblaze, .digitalOcean, .wasabi:
            guard expected.folder.nameSearch == nil else { throw S3Failure.versionHistoryUnavailable }
        case .scaleway:
            guard expected.canBrowseScalewayVersions else { throw S3Failure.versionHistoryUnavailable }
        default: break
        }
        let result = try await run { try await client.versionHistory(for: selected, page: expected.id) }
        _ = try checkedObject(item, in: expected)
        return result
    }

    public func deletedObjects(in expected: S3BucketPage) async throws -> S3DeletedObjects {
        let (client, page) = try checkedDeletedObjectsPage(expected)
        let result = try await run { try await client.deletedObjects(prefix: page.prefix, page: page.id) }
        _ = try checkedDeletedObjectsPage(expected)
        return result
    }

    public func bucketVersioning(in expected: S3BucketPage) async throws -> S3BucketVersioning {
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard page.canCheckBucketSettings, client.target.root.isEmpty else { throw S3Failure.bucketVersioningUnavailable }
        let result = try await run { try await client.bucketVersioning() }
        guard self.page?.id == expected.id else { throw S3Failure.changed }
        return result
    }

    /// Read the reported versioning state of a signed Scaleway project bucket.
    public func scalewayBucketVersioning(in expected: S3BucketPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ScalewayBucketVersioning {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id, page.folder.connectionID == expected.folder.connectionID
        else { throw S3Failure.changed }
        guard page.canCheckScalewayVersioning, client.target.service == .scaleway, client.target.root.isEmpty
        else { throw S3Failure.bucketVersioningUnavailable }
        let report = try await run { try await client.readScalewayBucketVersioning(confirming: current) }
        guard await current(), self.page?.id == page.id else { throw S3Failure.changed }
        return report
    }

    /// Read Wasabi's bucket-wide Compliance policy from the selected bucket root.
    public func wasabiBucketCompliance(in expected: S3BucketPage) async throws -> WasabiBucketCompliance {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id, page.folder.connectionID == expected.folder.connectionID
        else { throw S3Failure.changed }
        guard page.canCheckWasabiCompliance, client.target.service == .wasabi, client.target.root.isEmpty
        else { throw WasabiBucketComplianceFailure.unavailable }
        let report = try await run { try await client.wasabiBucketCompliance() }
        guard self.page?.id == page.id else { throw S3Failure.changed }
        return report
    }

    public func bucketPublicAccess(in expected: S3BucketPage) async throws -> S3BucketPublicAccess {
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard page.canCheckBucketSettings, client.target.root.isEmpty else { throw S3Failure.bucketPublicAccessUnavailable }
        let result = try await run { try await client.bucketPublicAccess() }
        guard self.page?.id == expected.id else { throw S3Failure.changed }
        return result
    }

    public func bucketEncryption(in expected: S3BucketPage) async throws -> S3BucketEncryption {
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard page.canCheckBucketSettings, client.target.root.isEmpty else { throw S3Failure.bucketEncryptionUnavailable }
        let result = try await run { try await client.bucketEncryption() }
        guard self.page?.id == expected.id else { throw S3Failure.changed }
        return result
    }

    public func bucketLifecycle(in expected: S3BucketPage) async throws -> S3BucketLifecycle {
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard page.canCheckBucketSettings, client.target.root.isEmpty else { throw S3Failure.bucketLifecycleUnavailable }
        let result = try await run { try await client.bucketLifecycle() }
        guard self.page?.id == expected.id else { throw S3Failure.changed }
        return result
    }

    public func backblazeBucketLifecycle(in expected: S3BucketPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> BackblazeBucketLifecycle {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id, page.folder.connectionID == expected.folder.connectionID,
              page.canCheckBackblazeLifecycle, client.target.service == .backblaze, client.target.root.isEmpty
        else { throw S3Failure.changed }
        let report = try await run {
            guard await current() else { throw S3Failure.changed }
            return try await client.backblazeBucketLifecycle()
        }
        guard await current(), self.page?.id == page.id else { throw S3Failure.changed }
        return report
    }

    public func bucketObjectLock(in expected: S3BucketPage) async throws -> S3BucketObjectLock {
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard page.canCheckBucketSettings, client.target.root.isEmpty else { throw S3Failure.bucketObjectLockUnavailable }
        let result = try await run { try await client.bucketObjectLock() }
        guard self.page?.id == expected.id else { throw S3Failure.changed }
        return result
    }

    public func objectTags(for item: S3BucketItem, in expected: S3BucketPage,
                           confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> S3ObjectTags {
        let (client, selected) = try displayedObject(item, in: expected)
        guard page?.canReadObjectTags(selected) == true else { throw S3Failure.objectTagsRequireVersion }
        let report = try await run { try await client.objectTags(for: selected, confirming: current) }
        _ = try displayedObject(item, in: expected)
        return report
    }

    public func objectLockStatus(for item: S3BucketItem, in expected: S3BucketPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> S3ObjectLockStatus {
        let (client, selected) = try displayedObject(item, in: expected)
        guard page?.canCheckObjectVersionMetadata(selected) == true else { throw S3Failure.objectLockRequiresVersion }
        let result = try await run { try await client.objectLockStatus(for: selected, confirming: current) }
        _ = try displayedObject(item, in: expected)
        return result
    }

    public func readTextVersion(_ id: UUID, from history: S3VersionHistory,
                                in expected: S3BucketPage) async throws -> TextDocumentValue {
        let (client, version) = try checkedVersion(id, from: history, in: expected)
        let bytes = try await run { try await client.readEarlier(version, from: history, within: Self.maximumTextBytes) }
        _ = try checkedVersion(id, from: history, in: expected)
        return try Self.versionText(bytes)
    }

    public func compareTextVersion(_ id: UUID, from history: S3VersionHistory,
                                   in expected: S3BucketPage) async throws -> TextComparisonDocuments {
        let (client, version) = try checkedVersion(id, from: history, in: expected)
        guard version.size <= Self.maximumTextBytes else { throw S3Failure.unsupportedObject }
        let pair = try await run {
            let current = try await client.readHistoryCurrent(history, within: Self.maximumTextBytes)
            let saved = try await client.readEarlier(version, from: history, within: Self.maximumTextBytes)
            return try TextComparisonDocuments(left: Self.versionText(saved), right: Self.versionText(current))
        }
        _ = try checkedVersion(id, from: history, in: expected)
        return pair
    }

    static func versionText(_ bytes: Data) throws -> TextDocumentValue {
        do { return try TextDocumentValue.original(bytes) }
        catch { throw S3Failure.unsupportedText }
    }

    public func readImage(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> CloudRasterSnapshot {
        let (client, selected) = try checkedObject(item, in: expected)
        guard selected.canPreviewImage else { throw ArchiveImagePreviewFailure.invalidImage }
        let snapshot = try await run {
            let bytes = try await client.read(selected, within: CloudRasterSnapshot.maximumBytes)
            return try await CloudRasterSnapshot.decode(bytes, named: selected.name)
        }
        _ = try checkedObject(item, in: expected)
        return snapshot
    }

    public func readPreviewBytes(_ item: S3BucketItem, in expected: S3BucketPage, limit: Int = 25 * 1024 * 1024) async throws -> Data {
        let (client, selected) = try checkedObject(item, in: expected)
        let bytes = try await run { try await client.read(selected, within: limit) }
        _ = try checkedObject(item, in: expected)
        return bytes
    }

    public func nextcloudCopySource(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> S3NextcloudCopySource {
        let (client, selected) = try checkedObject(item, in: expected)
        guard selected.canCopyToNextcloud, client.target.service == .amazon else { throw S3Failure.unsupportedObject }
        let version = try await run {
            try await client.observeVersion(selected, within: NextcloudUploadSource.maximumSingleFileBytes).version
        }
        _ = try checkedObject(item, in: expected)
        return .init(session: self, page: expected, item: selected, version: version)
    }

    func readNextcloudCopy(_ source: S3NextcloudCopySource) async throws -> Data {
        let (client, item) = try checkedObject(source.item, in: source.page)
        let result = try await run {
            try await client.readWithVersion(item, within: NextcloudUploadSource.maximumBytes, requiring: source.version)
        }
        _ = try checkedObject(item, in: source.page)
        return result.bytes
    }

    func validateNextcloudCopy(_ source: S3NextcloudCopySource) async throws {
        let (client, item) = try checkedObject(source.item, in: source.page)
        try await run {
            guard try await client.observeVersion(item, within: source.byteCount).version == source.version
            else { throw S3Failure.changed }
        }
        _ = try checkedObject(item, in: source.page)
    }

    func stageNextcloudCopy(_ source: S3NextcloudCopySource, into spool: ProviderTransferSpool,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        receivedBytes: @escaping @Sendable (Int, Int) async -> Void) async throws -> ProviderStagedTransferBody {
        let (client, item) = try checkedObject(source.item, in: source.page)
        guard source.requiresStaging else { throw S3Failure.changed }
        let staged = try await run {
            try await client.receiveCurrent(item, into: spool, requiring: source.version,
                confirming: current, receivedBytes: receivedBytes)
            return try await spool.seal(expectedSHA256: nil)
        }
        _ = try checkedObject(item, in: source.page)
        return staged
    }

    public func inspectFolderDownload(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> S3FolderDownload {
        let (client, folder) = try checkedFolderDownload(item.id, in: expected)
        let (snapshot, versions) = try await run {
            let deadline = ContinuousClock.now + .seconds(45)
            let snapshot = try await client.captureDownloadTree(folder, deadline: deadline)
            var versions: [S3BucketClient.ObjectVersion] = []
            for file in snapshot.files {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw S3Failure.unavailable }
                let observed = try await client.observeVersion(file.item, within: CloudDownloadProducer.maximumBufferedBytes)
                versions.append(observed.version)
            }
            guard try await client.captureDownloadTree(folder, deadline: deadline) == snapshot else { throw S3Failure.changed }
            return (snapshot, versions)
        }
        _ = try checkedFolderDownload(item.id, in: expected)
        return .init(page: expected.id, item: item.id, folder: folder, inventory: snapshot, versions: versions)
    }

    public func prepareFolderDownload(_ download: S3FolderDownload, in expected: S3BucketPage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection? = nil,
        progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedDirectoryPlan {
        let (client, folder) = try checkedFolderDownload(download.item, in: expected)
        guard expected.id == download.page, folder == download.folder, destination.isFileURL else { throw S3Failure.changed }
        let name = destination.lastPathComponent
        let (target, producer) = try await run {
            guard await current() else { throw S3Failure.changed }
            let target = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
                chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalFolderDownload(target, name: name,
                longestPathBytes: download.inventory.manifest.longestPathBytes, observing: directorySelection)
            let deadline = ContinuousClock.now + .seconds(45)
            func validateFolder() async throws {
                guard await current(), try await client.captureDownloadTree(folder, deadline: deadline) == download.inventory
                else { throw S3Failure.changed }
            }
            try await validateFolder()
            var members: [CloudDownloadProducer] = []
            for (file, version) in zip(download.inventory.files, download.versions) {
                guard await current() else { throw S3Failure.changed }
                guard ContinuousClock.now < deadline else { throw S3Failure.unavailable }
                let verified = try await client.readWithVersion(file.item, within: CloudDownloadProducer.maximumBufferedBytes,
                    requiring: version)
                members.append(.init(body: verified.bytes, access: access))
                await progress?(members.count)
            }
            try await validateFolder()
            return (target, CloudFolderDownloadProducer(manifest: download.inventory.manifest, contents: members, access: access))
        }
        _ = try checkedFolderDownload(download.item, in: expected)
        let plan = try await operations.prepareLocalFolderDownload(target, name: name) { check in
            try check()
            return producer
        }
        do {
            guard await current() else { throw S3Failure.changed }
            _ = try checkedFolderDownload(download.item, in: expected)
            return plan
        } catch {
            await operations.discardUnusedReceivedDirectory(plan)
            throw error
        }
    }

    func checkedFolderDownload(_ id: UUID, in expected: S3BucketPage) throws -> (S3BucketClient, S3BucketLocation) {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id, page.folder.connectionID == client.root.connectionID,
              let folder = page.folderDownloadTarget(id) else { throw S3Failure.changed }
        return (client, folder)
    }

    public func prepareDownload(_ item: S3BucketItem, in expected: S3BucketPage, to destination: URL,
                                using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                retaining access: any Sendable, observing directorySelection: FileOperationSelection? = nil,
                                stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        let (client, selected) = try checkedObject(item, in: expected)
        return try await prepareObjectDownload(selected, in: expected, to: destination, using: operations,
            chosenCloudRoots: chosenCloudRoots, observing: directorySelection, confirming: current) {
                if selected.requiresDownloadStaging, let size = selected.byteCount {
                    return try await Self.stageDownload(size: Int(size), in: stateDirectory, retaining: access) { spool in
                        try await client.receiveCurrent(selected, into: spool, confirming: current, receivedBytes: receivedBytes)
                    }
                }
                return .init(body: try await client.read(selected, within: CloudDownloadProducer.maximumBufferedBytes), access: access)
            }
    }

    public func checkArchiveAvailability(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> S3ArchiveReview {
        let (client, selected) = try checkedArchive(item, in: expected)
        let result = try await run { try await client.observeArchive(selected, on: expected.id) }
        _ = try checkedArchive(item, in: expected)
        return result
    }

    /// One Standard retrieval request for a single immutable, reviewed S3 version.
    public func requestArchiveRestore(_ review: S3ArchiveReview, for item: S3BucketItem, in expected: S3BucketPage,
        history: S3ArchiveRestoreHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> S3ArchiveRestoreOutcome {
        let (client, page, account) = try checkedArchiveRestorePage(expected)
        let (_, selected) = try checkedArchive(item, in: expected)
        guard client.allowsArchiveRestoreRequests, page.canUpload, review.matches(selected, in: page), review.canRequestRestore,
              let version = review.version.version else { throw S3Failure.archiveRestoreUnavailable }
        let intent = S3ArchiveRestoreIntent(formatVersion: 1, id: UUID(), account: account,
            parentComponents: (client.target.root + page.folder.components).map { Data($0.utf8) }, objectName: Data(selected.name.utf8),
            objectVersion: version, etag: review.version.tag.value, size: review.version.size, storageClass: review.storageClass)
        let key = try client.archiveKey(intent)
        guard selected.key?.utf8.elementsEqual(key.utf8) == true else { throw S3Failure.changed }
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw S3Failure.changed }
            try await client.requireRestorableArchive(selected, matching: review)
            guard await current() else { throw S3Failure.changed }
            let record = try await history.add(intent)
            defer { withExtendedLifetime(record) {} }
            var submitted = false
            do {
                try await client.requireRestorableArchive(selected, matching: review)
                guard await current() else { throw S3Failure.changed }
                let request = try client.archiveRestoreRequest(intent, at: key)
                try Task.checkCancellation()
                submitted = true
                return try await client.submitArchiveRestore(request)
            } catch {
                if submitted { return .needsReview }
                let retired = await Task.detached(priority: .utility) {
                    do { try await history.retire(record); return true }
                    catch { return false }
                }.value
                if !retired { return .notSubmittedWithLocalRecord }
                throw error
            }
        }
    }

    public func pendingArchiveRestores(in expected: S3BucketPage, history: S3ArchiveRestoreHistory) async throws -> [S3ArchiveRestoreRecord] {
        let (client, page, account) = try checkedArchiveRestorePage(expected)
        let records = try await history.pending(account: account)
        _ = try checkedArchiveRestorePage(expected)
        return records.filter { $0.intent.isVisible(under: client.target.root + page.folder.components) }
    }

    public func checkArchiveRestore(_ record: S3ArchiveRestoreRecord, in expected: S3BucketPage, history: S3ArchiveRestoreHistory)
        async throws -> S3ArchiveReview.Availability {
        let (client, page, account) = try checkedArchiveRestorePage(expected)
        guard record.intent.account == account, record.intent.isVisible(under: client.target.root + page.folder.components)
        else { throw S3Failure.changed }
        let availability = try await run {
            let held = try await history.reserve(record)
            defer { withExtendedLifetime(held) {} }
            return try await client.checkArchiveRestore(held.intent)
        }
        _ = try checkedArchiveRestorePage(expected)
        return availability
    }

    public func clearArchiveRestore(_ record: S3ArchiveRestoreRecord, in expected: S3BucketPage, history: S3ArchiveRestoreHistory)
        async throws {
        let (client, page, account) = try checkedArchiveRestorePage(expected)
        guard record.intent.account == account, record.intent.isVisible(under: client.target.root + page.folder.components)
        else { throw S3Failure.changed }
        try await run {
            let held = try await history.reserve(record)
            try Task.checkCancellation()
            try await history.retire(held)
        }
    }

    public func prepareRestoredArchiveDownload(_ review: S3ArchiveReview, for item: S3BucketItem, in expected: S3BucketPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        guard review.matches(item, in: expected), review.canDownload else { throw S3Failure.archiveDownloadUnavailable }
        let (client, selected) = try checkedArchive(item, in: expected)
        return try await prepareObjectDownload(selected, in: expected, to: destination, using: operations,
            chosenCloudRoots: chosenCloudRoots, observing: nil, readingRestoredArchive: true, confirming: current) {
                if review.requiresDownloadStaging {
                    return try await Self.stageDownload(size: Int(review.version.size), in: stateDirectory, retaining: access) { spool in
                        let key = try await client.checkedRestoredArchive(selected, matching: review)
                        try await client.receiveObject(key, version: review.version, into: spool, confirming: current, receivedBytes: receivedBytes)
                    }
                }
                let key = try await client.checkedRestoredArchive(selected, matching: review)
                guard await current() else { throw S3Failure.changed }
                return .init(body: try await client.readCheckedBytes(at: key, version: review.version), access: access)
            }
    }

    public func prepareVersionDownload(_ id: UUID, from history: S3VersionHistory, in expected: S3BucketPage,
                                       to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                       retaining access: any Sendable,
                                       stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                       confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        let (client, version) = try checkedVersion(id, from: history, in: expected)
        return try await prepareObjectDownload(history.item, in: expected, to: destination, using: operations,
            chosenCloudRoots: chosenCloudRoots, observing: nil, confirming: current) {
                if version.size > CloudDownloadProducer.maximumBufferedBytes {
                    return try await Self.stageDownload(size: Int(version.size), in: stateDirectory, retaining: access) { spool in
                        try await client.receiveEarlier(version, from: history, into: spool, confirming: current, receivedBytes: receivedBytes)
                    }
                }
                return .init(body: try await client.readEarlier(version, from: history, within: CloudDownloadProducer.maximumBufferedBytes),
                    access: access)
            }
    }

    func prepareObjectDownload(_ item: S3BucketItem, in expected: S3BucketPage, to destination: URL,
                                       using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                       observing directorySelection: FileOperationSelection?,
                                       readingRestoredArchive: Bool = false,
                                       confirming current: @escaping @MainActor @Sendable () -> Bool,
                                       loading read: @escaping @Sendable () async throws -> CloudDownloadProducer) async throws -> ReceivedFilePlan {
        try await prepareCheckedDownload(to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            observing: directorySelection, confirming: current, checkingPage: {
                if readingRestoredArchive { _ = try checkedArchive(item, in: expected) }
                else { _ = try checkedObject(item, in: expected) }
            }, loading: read)
    }

    public func prepareDeletedObjectDownload(_ id: UUID, from report: S3DeletedObjects, in expected: S3BucketPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        let (client, page) = try checkedDeletedObjectsPage(expected)
        guard report.page == page.id, let item = report.items.first(where: { $0.id == id }), let previous = item.previous else {
            throw S3Failure.changed
        }
        return try await prepareCheckedDownload(to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            observing: nil, confirming: current, checkingPage: { _ = try checkedDeletedObjectsPage(expected) }) {
                if item.requiresDownloadStaging {
                    return try await Self.stageDownload(size: Int(previous.size), in: stateDirectory, retaining: access) { spool in
                        try await client.receiveDeletedObject(item, previous: previous, into: spool,
                            confirming: current, receivedBytes: receivedBytes)
                    }
                }
                return .init(body: try await client.readDeletedObject(item, previous: previous, confirming: current), access: access)
            }
    }

    func prepareCheckedDownload(to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
        observing directorySelection: FileOperationSelection?, confirming current: @escaping @MainActor @Sendable () -> Bool,
        checkingPage: () throws -> Void, loading read: @escaping @Sendable () async throws -> CloudDownloadProducer) async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let name = destination.lastPathComponent
        let (directory, producer): (LocalFilePublicationDirectory, CloudDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) {
            let target = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(), chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalDownloadDestinations(target, names: [name], observing: directorySelection)
            guard await current() else { throw FileOperationFailure.sourceChanged }
            return (target, try await read())
        }
        let plan: ReceivedFilePlan
        do {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            try checkingPage()
            plan = try await operations.prepareLocalDownload(directory, name: name) { check in
                try check()
                return producer
            }
        } catch {
            await producer.closeAndDrain()
            throw error
        }
        do {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            try checkingPage()
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }

    static func stageDownload(size: Int, in stateDirectory: URL?, retaining access: any Sendable,
        receive: (ProviderTransferSpool) async throws -> Void) async throws -> CloudDownloadProducer {
        guard let stateDirectory else { throw S3Failure.downloadStagingUnavailable }
        let spool = try await ProviderTransferSpool.openS3Download(in: stateDirectory, expectedBytes: size)
        do {
            try await receive(spool)
            let staged = try await spool.seal(expectedSHA256: nil)
            return .init(staged: staged, access: access)
        } catch {
            await spool.closeAndDrain()
            throw error
        }
    }

    public func upload(_ source: S3UploadSource, named name: String, in expected: S3BucketPage,
                       excluding roots: [URL], history: S3UploadHistory,
                       reporting progress: (@MainActor @Sendable (S3StagedUploadProgress) -> Void)? = nil,
                       confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        if expected.service == .cloudflare, !(1...Self.maximumCloudflareUploadBytes).contains(source.byteCount) {
            throw S3Failure.cloudflareUploadSize
        }
        if S3UploadSource.stagedSizes.contains(source.byteCount) {
            let (client, page, binding) = try checkedUploadPage(expected)
            guard page.service == .amazon, page.canUpload else { throw S3Failure.uploadUnavailable }
            return try await run(deliveringSettlement: true) {
                try client.requireVacant(name, in: page)
                guard await current() else { throw S3Failure.changed }
                let spool = try await history.stage(bytes: source.byteCount)
                let outcome: S3UploadOutcome
                do {
                    let staged = try await source.stage(excluding: roots, into: spool)
                    outcome = try await Self.publishCheckedNewObject(named: name, in: page, client: client,
                        binding: binding, history: history, confirming: current, checkingSourcePage: {
                            try await source.validate(excluding: roots)
                        }, loading: { .stagedUpload(staged, progress: progress) }, rechecking: { _ in }).outcome
                } catch {
                    await spool.closeAndDrain()
                    throw error
                }
                await spool.closeAndDrain()
                return outcome
            }
        }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current, loading: {
            let bytes = try await source.read(excluding: roots)
            guard bytes.count == source.byteCount else { throw S3Failure.localUploadChanged }
            return .upload(bytes)
        }, rechecking: { bytes in
            guard try await source.read(excluding: roots) == bytes else { throw S3Failure.localUploadChanged }
        })
    }

    public func uploadLocalFiles(_ sources: [S3UploadSource], in expected: S3BucketPage, excluding roots: [URL],
                                 history: S3UploadHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
                                 reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> CloudUploadGroupReport {
        if expected.service == .scaleway {
            return try await uploadScalewayLocalFiles(sources, in: expected, excluding: roots, history: history,
                confirming: current, reporting: progress)
        }
        let (client, page, binding) = try checkedUploadPage(expected)
        guard page.canUpload, page.service == .amazon || page.service == .cloudflare else { throw S3Failure.uploadUnavailable }
        let files = sources.map { CloudUploadGroup.File(name: $0.name, bytes: $0.byteCount, source: $0) }
        guard CloudUploadGroup.valid(files, acceptsName: S3UploadIntent.acceptsName, matches: S3UploadIntent.namesMatch)
        else { throw S3Failure.invalidUploadGroup }
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw S3Failure.changed }
            let listed = try await client.list(page.folder)
            return await CloudUploadGroup.perform(files, checkingSlot: { file in
                guard await current() else { throw CancellationError() }
                try client.requireVacant(file.name, in: page)
                try client.requireVacant(file.name, in: listed)
                try await file.source.validate(excluding: roots)
            }, reporting: progress, writing: { file in
                guard await current() else { throw CancellationError() }
                let publication = try await Self.publishCheckedNewObject(named: file.name, in: listed, client: client,
                    binding: binding, history: history, confirming: current, loading: {
                        .upload(try await file.source.read(excluding: roots))
                    }, rechecking: { bytes in
                        guard try await file.source.read(excluding: roots) == bytes else { throw S3Failure.localUploadChanged }
                    })
                return try publication.outcome.groupOutcome()
            }, message: { ($0 as? S3Failure ?? .unavailable).userMessage })
        }
    }

    public func createEmptyItem(_ item: S3EmptyItemKind, named name: String, in expected: S3BucketPage,
                                history: S3UploadHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        guard expected.canCreate(item) else { throw S3Failure.uploadUnavailable }
        guard item.acceptsName(name) else { throw S3Failure.invalidUploadName }
        if expected.service == .scaleway {
            return try await publishScalewayCopy(named: name, in: expected, byteCount: 0, emptyItem: item, history: history,
                confirming: current, loading: { Data() }, rechecking: { _ in })
        }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current,
            emptyItem: item, loading: { .upload(Data()) }, rechecking: { _ in })
    }

    public func uploadLocalFolder(_ source: S3UploadFolder, named name: String, in expected: S3BucketPage,
                                  excluding roots: [URL], history: S3UploadHistory,
                                  confirming current: @escaping @MainActor @Sendable () -> Bool,
                                  reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> S3FolderUploadReport {
        let (client, page, binding) = try checkedUploadPage(expected)
        guard page.canUploadLocalFolder else { throw S3Failure.uploadUnavailable }
        let target = try client.uploadFolderLocation(named: name, from: page, children: source.fileNames)
        return try await run(deliveringSettlement: true) {
            try await source.validate(excluding: roots)
            let created = try await Self.publishCheckedNewObject(named: name, in: page, client: client, binding: binding,
                history: history, confirming: current, emptyItem: .folder, loading: { .upload(Data()) },
                rechecking: { _ in try await source.validate(excluding: roots) })
            guard created.outcome == .created, let folder = created.folder else { return .init(folder: created.outcome, files: nil) }
            if source.files.isEmpty {
                return .init(folder: .created, files: .init(verified: 0, total: 0, stop: nil))
            }
            let files: CloudUploadGroupReport
            do {
                guard await current() else { throw CancellationError() }
                let first = try await client.list(target)
                guard first.canUpload, first.items.isEmpty else { throw S3Failure.changed }
                files = await CloudUploadGroup.perform(source.files, checkingSlot: { file in
                    guard await current() else { throw CancellationError() }
                    try client.requireVacant(file.name, in: first)
                }, reporting: progress, writing: { file in
                    guard await current() else { throw CancellationError() }
                    try await client.requireSameNewFolder(folder, for: target)
                    try await source.validate(excluding: roots)
                    let publication = try await Self.publishCheckedNewObject(named: file.name, in: first, client: client, binding: binding,
                        history: history, confirming: current, under: folder, loading: {
                            .upload(try await source.read(file.source, excluding: roots))
                        }, rechecking: { bytes in
                            try await source.validate(excluding: roots)
                            guard try await source.read(file.source, excluding: roots) == bytes else { throw S3Failure.localUploadChanged }
                        })
                    return try publication.outcome.groupOutcome()
                }, message: { ($0 as? S3Failure ?? .unavailable).userMessage })
            } catch {
                let stop: CloudUploadGroupReport.Stop = if Task.isCancelled || error is CancellationError { .cancelled }
                    else { .refused(name: name, reason: (error as? S3Failure ?? .unavailable).userMessage) }
                files = .init(verified: 0, total: source.files.count, stop: stop)
            }
            return .init(folder: .created, files: files)
        }
    }

    public func copyFromNextcloud(_ source: WebDAVCopySource, named name: String, in expected: S3BucketPage,
                                  history: S3UploadHistory,
                                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        guard source.provider == .nextcloud, (1...S3UploadSource.maximumBytes).contains(source.byteCount),
              expected.service == .amazon, expected.canUpload else { throw S3Failure.uploadUnavailable }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current, loading: {
            let bytes = try await source.read()
            guard bytes.count == source.byteCount else { throw WebDAVFailure.changed }
            return .upload(bytes)
        }, rechecking: { _ in try await source.revalidate() })
    }

    public func bucketCopySource(_ item: S3BucketItem, in expected: S3BucketPage) throws -> S3BucketCopySource {
        let (_, selected) = try checkedBucketCopyObject(item, in: expected)
        return .init(session: self, page: expected, item: selected)
    }

    public func copyWithinBucket(_ source: S3BucketCopySource, named name: String, in expected: S3BucketPage,
                                 history: S3UploadHistory,
                                 confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        guard source.session !== self, expected.canReceiveCopy(from: source.page) else { throw S3Failure.changed }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current, checkingSourcePage: {
            _ = try await source.session.bucketCopySource(source.item, in: source.page)
        }, loading: { try await source.session.readBucketCopy(source) }, rechecking: { _ in })
    }

    func readBucketCopy(_ source: S3BucketCopySource) async throws -> NewObjectPayload {
        let (client, item) = try checkedBucketCopyObject(source.item, in: source.page)
        let parent = source.page.folder.components
        let maximum = source.page.service == .cloudflare ? Self.maximumCloudflareUploadBytes : S3UploadSource.maximumBytes
        let captured = try await run { try await Self.captureCopyPayload(for: item, under: parent, using: client, within: maximum) }
        _ = try checkedBucketCopyObject(source.item, in: source.page)
        return captured
    }

    static func captureCopyPayload(for item: S3BucketItem, under parent: [String], using client: S3BucketClient,
                                           within maximum: Int = S3UploadSource.maximumBytes) async throws -> NewObjectPayload {
        if item.canDuplicateWithServerChecksum {
            return .checksummedCopy(try await client.observeServerCopyVersion(item), item: item, parent: parent)
        }
        let checked = try await client.readWithVersion(item, within: maximum)
        return .copy(checked.bytes, item: item, version: checked.version, parent: parent)
    }

    public func publishTextCopy(_ contents: TextDocumentValue, named name: String, of original: S3EditorDraft,
                                in expected: S3BucketPage, history: S3UploadHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        let (client, selected) = try checkedDraft(original, in: expected)
        guard expected.canUploadScalewayFile || expected.canUpload && (expected.service == .amazon || expected.service == .cloudflare)
        else { throw S3Failure.uploadUnavailable }
        guard Self.acceptsDraftName(name, differingFrom: original.name) else { throw S3Failure.invalidUploadName }
        let bytes = contents.encoded
        guard bytes.count <= Self.maximumTextBytes else { throw S3Failure.invalidDraft }
        let checkOriginal: @Sendable () async throws -> Void = {
            guard try await client.observeVersion(selected, within: Self.maximumTextBytes).version == original.version else {
                throw S3Failure.changed
            }
        }
        if expected.service == .scaleway {
            guard contents.format.encoding == .utf8, let version = original.version.version,
                  S3BucketClient.isScalewayNumberedVersion(version) else { throw S3Failure.invalidDraft }
            let emptyItem: S3EmptyItemKind? = bytes.isEmpty ? .textFile : nil
            return try await publishScalewayCopy(named: name, in: expected, byteCount: bytes.count, emptyItem: emptyItem, history: history,
                confirming: current, loading: { bytes }, rechecking: { _ in try await checkOriginal() })
        }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current,
            emptyItem: bytes.isEmpty ? .textFile : nil, loading: { .upload(bytes) },
            rechecking: { _ in try await checkOriginal() })
    }

    public func duplicate(_ item: S3BucketItem, named name: String, in expected: S3BucketPage, history: S3UploadHistory,
                          confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        let (client, selected) = try displayedObject(item, in: expected)
        guard expected.canUpload || expected.canUploadScalewayFile else { throw S3Failure.uploadUnavailable }
        guard expected.canDuplicate(selected) else { throw S3Failure.unsupportedObject }
        guard Self.acceptsDraftName(name, differingFrom: selected.name) else { throw S3Failure.invalidUploadName }
        if expected.service == .scaleway {
            let carrier = try await run {
                guard await current() else { throw S3Failure.changed }
                try await client.requireScalewayProjectBucket()
                return try await client.observeScalewayCopyVersion(selected)
            }
            guard let number = carrier.version.version else { throw S3Failure.changed }
            return try await publishScalewayCopy(named: name, in: expected, byteCount: Int(carrier.version.size), history: history,
                confirming: current, loading: {
                    try await client.readCheckedBytes(at: carrier.key, version: carrier.version,
                        query: [.init(name: "versionId", value: number)])
                }, rechecking: { _ in
                    guard try await client.observeScalewayCopyVersion(selected).version == carrier.version else {
                        throw S3Failure.changed
                    }
                })
        }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current, loading: {
            try await Self.captureCopyPayload(for: selected, under: expected.folder.components, using: client,
                within: expected.service == .cloudflare ? Self.maximumCloudflareUploadBytes : S3UploadSource.maximumBytes)
        }, rechecking: { _ in })
    }

    public func copyEarlierVersion(_ id: UUID, from versions: S3VersionHistory, named name: String, in expected: S3BucketPage,
                                   history: S3UploadHistory,
                                   confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        let (client, version) = try checkedVersion(id, from: versions, in: expected)
        let scaleway = expected.service == .scaleway && expected.canBrowseScalewayVersions && expected.canUploadScalewayFile
        guard scaleway || expected.service == .amazon && expected.canUpload else { throw S3Failure.uploadUnavailable }
        guard !versions.isIncomplete, (1...Int64(S3UploadSource.maximumBytes)).contains(version.size)
        else { throw S3Failure.unsupportedObject }
        guard Self.acceptsDraftName(name, differingFrom: versions.item.name) else { throw S3Failure.invalidUploadName }
        if scaleway {
            return try await publishScalewayCopy(named: name, in: expected, byteCount: Int(version.size), history: history,
                confirming: current, loading: {
                    try await client.readEarlier(version, from: versions, within: S3UploadSource.maximumBytes)
                }, rechecking: { _ in
                    try await client.validateEarlier(version, from: versions, within: S3UploadSource.maximumBytes)
                })
        }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current, loading: {
            .upload(try await client.readEarlier(version, from: versions, within: S3UploadSource.maximumBytes))
        }, rechecking: { _ in
            try await client.validateEarlier(version, from: versions, within: S3UploadSource.maximumBytes)
        })
    }

    /// Save the checked earlier bytes at a different key. No request changes the
    /// original key or its delete marker.
    public func copyDeletedObject(_ id: UUID, from report: S3DeletedObjects, named name: String, in expected: S3BucketPage,
                                  history: S3UploadHistory,
                                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        let (client, page) = try checkedDeletedObjectsPage(expected)
        guard page.canUpload else { throw S3Failure.uploadUnavailable }
        guard report.page == page.id, let item = report.items.first(where: { $0.id == id }) else { throw S3Failure.changed }
        guard !report.isIncomplete, item.canSaveNewCopy, let previous = item.previous else { throw S3Failure.unsupportedObject }
        guard Self.acceptsDraftName(name, differingFrom: item.name) else { throw S3Failure.invalidUploadName }
        return try await publishNewObject(named: name, in: page, history: history, confirming: current, loading: {
            .upload(try await client.readDeletedObject(item, previous: previous, confirming: current))
        }, rechecking: { _ in
            try await client.validateDeletedObject(item, previous: previous, confirming: current)
        })
    }

    enum NewObjectPayload: Sendable {
        case upload(Data)
        case stagedUpload(ProviderStagedTransferBody, progress: S3UploadProgressHandler?)
        case copy(Data, item: S3BucketItem, version: S3BucketClient.ObjectVersion, parent: [String])
        case checksummedCopy(S3BucketClient.ServerCopyVersion, item: S3BucketItem, parent: [String])

        func intent(named name: String, in folder: S3BucketLocation, boundTo binding: Data, emptyItem: S3EmptyItemKind?) -> S3UploadIntent {
            let parent = folder.components.map { Data($0.utf8) }
            let size: Int, digest: Data, representation: Int
            switch self {
            case .upload(let bytes), .copy(let bytes, _, _, _):
                size = bytes.count
                digest = Data(SHA256.hash(data: bytes))
                representation = S3UploadIntent.representation(parentIsEmpty: parent.isEmpty, byteCount: size, emptyItem: emptyItem)
            case .stagedUpload(let body, _):
                size = body.length
                digest = body.digest
                representation = S3UploadIntent.stagedUploadRepresentation
            case .checksummedCopy(let proof, _, _):
                size = Int(proof.version.size)
                digest = proof.sha256
                representation = S3UploadIntent.checksumCopyRepresentation
            }
            return .init(version: representation, id: UUID(), account: binding, parentComponents: parent.isEmpty ? nil : parent,
                name: name, byteCount: size, digest: digest, emptyItem: emptyItem)
        }
    }

    func publishNewObject(named name: String, in expected: S3BucketPage, history: S3UploadHistory,
                                  confirming current: @escaping @MainActor @Sendable () -> Bool,
                                  emptyItem: S3EmptyItemKind? = nil,
                                  checkingSourcePage sourceIsCurrent: @escaping @Sendable () async throws -> Void = {},
                                  loading load: @escaping @Sendable () async throws -> NewObjectPayload,
                                  rechecking validate: @escaping @Sendable (Data) async throws -> Void) async throws -> S3UploadOutcome {
        let (client, page, binding) = try checkedUploadPage(expected)
        return try await run(deliveringSettlement: true) {
            try await Self.publishCheckedNewObject(named: name, in: page, client: client, binding: binding,
                history: history, confirming: current, emptyItem: emptyItem, checkingSourcePage: sourceIsCurrent,
                loading: load, rechecking: validate).outcome
        }
    }

    static func publishCheckedNewObject(named name: String, in page: S3BucketPage, client: S3BucketClient, binding: Data,
        history: S3UploadHistory, confirming current: @MainActor @Sendable () -> Bool, emptyItem: S3EmptyItemKind? = nil,
        under folder: S3BucketClient.CreatedFolder? = nil,
        checkingSourcePage sourceIsCurrent: @Sendable () async throws -> Void = {},
        loading load: @Sendable () async throws -> NewObjectPayload,
        rechecking validate: @Sendable (Data) async throws -> Void) async throws -> S3BucketClient.Publication {
        guard Self.acceptsUploadName(name) else { throw S3Failure.invalidUploadName }
        try client.requireVacant(name, in: page, emptyItem: emptyItem)
        guard await current() else { throw S3Failure.changed }
        try await client.requireVacant(name, in: client.list(page.folder), emptyItem: emptyItem)
        let payload = try await load()
        let intent = payload.intent(named: name, in: page.folder, boundTo: binding, emptyItem: emptyItem)
        let record = try await history.add(intent)
        var submitted = false
        do {
            try await client.requireVacant(name, in: client.list(page.folder), emptyItem: emptyItem)
            switch payload {
            case .upload(let bytes): try await validate(bytes)
            case .stagedUpload(let body, _): try body.validate()
            case .copy(let bytes, let item, let version, _):
                let maximum = page.service == .cloudflare ? maximumCloudflareUploadBytes : S3UploadSource.maximumBytes
                guard try await client.observeVersion(item, within: maximum).version == version
                else { throw S3Failure.changed }
                try await validate(bytes)
            case .checksummedCopy(let proof, let item, _):
                guard try await client.observeServerCopyVersion(item) == proof else { throw S3Failure.changed }
            }
            if emptyItem == .folder { try await client.requireVacantFolder(intent) }
            if let folder { try await client.requireSameNewFolder(folder, for: page.folder) }
            try await sourceIsCurrent()
            guard await current() else { throw S3Failure.changed }
            try Task.checkCancellation()
            let staged: S3BucketClient.PreparedStagedPut?
            if case .stagedUpload(let body, let progress) = payload { staged = try client.preparePut(intent, body: body, progress: progress) }
            else { staged = nil }
            try Task.checkCancellation()
            submitted = true
            let publication: S3BucketClient.Publication
            switch payload {
            case .upload(let bytes): publication = try await client.put(intent, bytes: bytes)
            case .stagedUpload:
                guard let staged else { throw S3Failure.changed }
                publication = try await client.put(staged)
            case .copy(let bytes, let item, let version, let parent):
                if page.service == .cloudflare {
                    publication = try await client.put(intent, bytes: bytes)
                } else {
                    publication = .init(try await client.copy(intent, from: item, version: version, under: parent))
                }
            case .checksummedCopy(let proof, let item, let parent):
                publication = .init(try await client.copy(intent, from: item, version: proof.version, under: parent))
            }
            switch publication.outcome {
            case .created:
                if let folder { try await client.requireSameNewFolder(folder, for: page.folder) }
                return await Self.retire(record, from: history) ? publication : .init(.createdWithLocalRecord)
            case .nameInUse: return .init(await Self.retire(record, from: history) ? .nameInUse : .stoppedWithLocalRecord)
            default: return publication
            }
        } catch {
            if submitted { return .init(.needsReview) }
            guard await Self.retire(record, from: history) else { return .init(.stoppedWithLocalRecord) }
            throw error
        }
    }

    public func pendingUploads(in expected: S3BucketPage, history: S3UploadHistory) async throws -> [S3UploadReview] {
        let (_, page, binding) = try checkedUploadPage(expected)
        let result = try await history.pending(account: binding)
        _ = try checkedUploadPage(expected)
        return result.filter { $0.intent.isVisible(in: page.folder) }
    }

    public func checkUpload(_ item: S3UploadReview, in expected: S3BucketPage, history: S3UploadHistory) async throws -> S3UploadStatus {
        let (client, page, binding) = try checkedUploadPage(expected)
        guard item.intent.account == binding, item.intent.isVisible(in: page.folder) else { throw S3Failure.changed }
        return try await run {
            let record = try await history.reserve(item)
            defer { withExtendedLifetime(record) {} }
            return try await client.check(item.intent)
        }
    }

    public func clearUpload(_ item: S3UploadReview, in expected: S3BucketPage, history: S3UploadHistory) async throws {
        let (_, page, binding) = try checkedUploadPage(expected)
        guard item.intent.account == binding, item.intent.isVisible(in: page.folder) else { throw S3Failure.changed }
        try await run {
            let record = try await history.reserve(item)
            try Task.checkCancellation()
            try await history.retire(record)
        }
    }

    static func retire(_ record: S3UploadHistory.Reservation, from history: S3UploadHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(record); return true }
            catch { return false }
        }.value
    }

    public func disconnect() async {
        let stopping = slot.invalidate()
        client = nil
        page = nil
        await stopping?.drain()
        slot.finishDrain(stopping)
    }

    func displayedObject(_ item: S3BucketItem, in expected: S3BucketPage) throws -> (S3BucketClient, S3BucketItem) {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id, let selected = page.items.first(where: { $0.id == item.id }),
              !selected.isFolder else { throw S3Failure.changed }
        return (client, selected)
    }

    func checkedObject(_ item: S3BucketItem, in expected: S3BucketPage) throws -> (S3BucketClient, S3BucketItem) {
        let displayed = try displayedObject(item, in: expected)
        guard displayed.1.canDownload else { throw S3Failure.unsupportedObject }
        return displayed
    }

    func checkedBucketCopyObject(_ item: S3BucketItem, in expected: S3BucketPage) throws -> (S3BucketClient, S3BucketItem) {
        let displayed = try displayedObject(item, in: expected)
        guard expected.canProvidePaneCopy(displayed.1)
        else { throw S3Failure.unsupportedObject }
        return displayed
    }

    func checkedArchive(_ item: S3BucketItem, in expected: S3BucketPage) throws -> (S3BucketClient, S3BucketItem) {
        let (client, selected) = try displayedObject(item, in: expected)
        guard expected.folder.nameSearch == nil, client.target.service == .amazon, selected.canCheckArchiveAvailability
        else { throw S3Failure.archiveDownloadUnavailable }
        return (client, selected)
    }

    func checkedArchiveRestorePage(_ expected: S3BucketPage) throws -> (S3BucketClient, S3BucketPage, Data) {
        try Task.checkCancellation()
        guard allowsArchiveRestores, expected.canReviewArchiveRestores else { throw S3Failure.archiveRestoreUnavailable }
        guard let client, let page, page.id == expected.id, page.folder.connectionID == expected.folder.connectionID
        else { throw S3Failure.changed }
        guard page.canReviewArchiveRestores, let account = client.archiveRestoreBinding else { throw S3Failure.archiveRestoreUnavailable }
        return (client, page, account)
    }

    func checkedUploadPage(_ expected: S3BucketPage) throws -> (S3BucketClient, S3BucketPage, Data) {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard page.canReviewUploads, let binding = client.uploadBinding
        else { throw S3Failure.uploadUnavailable }
        return (client, page, binding)
    }

    func checkedDraft(_ draft: S3EditorDraft, in expected: S3BucketPage) throws -> (S3BucketClient, S3BucketItem) {
        guard let page, page.id == expected.id, let item = page.original(for: draft) else { throw S3Failure.changed }
        return try checkedObject(item, in: expected)
    }

    func checkedVersion(_ id: UUID, from history: S3VersionHistory, in expected: S3BucketPage) throws
        -> (S3BucketClient, S3BucketClient.ObjectVersion) {
        let (client, _) = try checkedObject(history.item, in: expected)
        guard history.page == expected.id, history.service == client.target.service,
              let entry = history.entries.first(where: { $0.id == id }) else { throw S3Failure.changed }
        guard let version = entry.version else { throw S3Failure.unsupportedObject }
        return (client, version)
    }

    func checkedDeletedObjectsPage(_ expected: S3BucketPage) throws -> (S3BucketClient, S3BucketPage) {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard client.target.service == .amazon, page.canReviewDeletedObjects else { throw S3Failure.deletedObjectsUnavailable }
        return (client, page)
    }

    func run<Value: Sendable>(deliveringSettlement: Bool = false,
                                     discarding discard: (@Sendable (Value) async -> Void)? = nil,
                                     _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let lease = try slot.start(busyError: S3Failure.busy, work)
        defer { slot.finish(id: lease.id) }
        let result = try await ProviderSessionSlot.awaitTask(lease.task, deliveringSettlement: deliveringSettlement)
        do {
            guard slot.generation == lease.expectedGeneration else { throw S3Failure.changed }
            return result
        } catch {
            await discard?(result)
            throw error
        }
    }
}

