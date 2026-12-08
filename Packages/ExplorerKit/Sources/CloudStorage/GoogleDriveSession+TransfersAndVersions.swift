import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ArchiveProduction) import FileOperations
import Foundation

/// Metadata for the selected Shared Drive. A checked file can request a

@_spi(ApplicationOwnership)
extension GoogleDriveSession {
    public func readTextSnapshot(id: String, in page: GoogleDriveFolderPage? = nil) async throws -> GoogleDriveTextSnapshot {
        try await readTextSnapshot(id: id, in: page, matchingStoredRevision: nil)
    }

    /// A pane comparison is tied to the revision in the displayed row.
    public func readStoredTextForComparison(id: String, in page: GoogleDriveFolderPage) async throws -> TextDocumentValue {
        let revision = try Self.comparisonRevision(id, in: page)
        return try await readTextSnapshot(id: id, in: page, matchingStoredRevision: revision).contents
    }

    /// Recheck the displayed selection after reading the other pane. This
    /// operation fetches only current membership and file metadata.
    public func validateStoredTextForComparison(id: String, in page: GoogleDriveFolderPage) async throws {
        let revision = try Self.comparisonRevision(id, in: page)
        if page.isSharedDriveBrowser {
            let (file, _) = try await inspectSharedDriveItem(id: id, in: page, additionalFields: "sha256Checksum,capabilities(canDownload)")
            guard file.sharedDriveDownloadRevision == revision else { throw GoogleDriveFailure.changed }
            return
        }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.changed }
        let target = try itemForRead(id: id, in: page, connection: captured)
        guard target.item.downloadableRevision == revision else { throw GoogleDriveFailure.changed }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
        let file = try await observeReadItem(target, grant: live.grant, generation: current)
        guard file.downloadableRevision == revision, file.textRepresentation == .originalText else { throw GoogleDriveFailure.changed }
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
    }

    static func comparisonRevision(_ id: String, in page: GoogleDriveFolderPage) throws -> DriveDownloadRevision {
        guard let item = page.items.first(where: { $0.id == id }), item.canCompareStoredText,
              let revision = item.downloadableRevision else { throw GoogleDriveFailure.unsupportedItem }
        return revision
    }

    func readTextSnapshot(id: String, in page: GoogleDriveFolderPage?, matchingStoredRevision expected: DriveDownloadRevision?)
        async throws -> GoogleDriveTextSnapshot {
        if let page, page.isSharedDriveBrowser {
            let read = try beginSharedDriveItemRead(id: id, in: page)
            defer { finishSharedDriveRead(read.scope) }
            guard let selected = read.selected.textRepresentation else { throw GoogleDriveFailure.unsupportedItem }
            if let expected, selected != .originalText || read.selected.sharedDriveDownloadRevision != expected {
                throw GoogleDriveFailure.changed
            }
            let bytes: Data, item: Metadata
            if let mimeType = selected.exportMIME {
                (bytes, item) = try await readSharedDriveWorkspaceExport(read, as: mimeType, maximum: Self.maximumTextBytes)
            } else {
                guard let revision = read.selected.sharedDriveDownloadRevision else { throw GoogleDriveFailure.unsupportedItem }
                (bytes, item) = try await readSharedDriveBlob(read, matching: revision)
            }
            guard item.textRepresentation == selected else { throw GoogleDriveFailure.changed }
            return try .init(item: item.sharedDriveListingItem(includingContent: true), contents: TextDocumentValue.original(bytes),
                sharedDriveName: read.scope.drive.name)
        }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        let target = try itemForRead(id: id, in: page, connection: captured, allowingCollection: true)
        guard let selected = target.item.textRepresentation else { throw GoogleDriveFailure.unsupportedItem }
        if let expected, selected != .originalText || target.item.downloadableRevision != expected {
            throw GoogleDriveFailure.changed
        }
        let current = generation
        let attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        let before = try await observeReadItem(target, grant: connection.grant, generation: current)
        guard before.textRepresentation == selected else {
            throw GoogleDriveFailure.unsupportedItem
        }
        if let expected, before.downloadableRevision != expected { throw GoogleDriveFailure.changed }
        let body: Data, after: Metadata
        if let exportMIME = selected.exportMIME {
            (body, after) = try await readWorkspaceExport(before, as: exportMIME, grant: connection.grant, maximum: Self.maximumTextBytes) {
                try await observeReadItem(target, grant: connection.grant, generation: current)
            }
        } else {
            (body, after) = try await readBlob(before, for: target, grant: connection.grant,
                generation: current, maximum: Self.maximumTextBytes)
        }
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        try checkReadSelection(target, generation: current)
        guard after.textRepresentation == selected else { throw GoogleDriveFailure.changed }
        return try .init(item: target.presenting(after), contents: TextDocumentValue.original(body))
    }

    public func versionHistory(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveVersionHistory {
        try await withVersionRead(id, in: page) { read in
            let file = try await observeVersionFile(read)
            let limit = GoogleDriveRevisionMetadata.maximumPageSize
            let fields = file.isWorkspaceDocument ? GoogleDriveRevisionMetadata.workspaceFields : GoogleDriveRevisionMetadata.storedHistoryFields
            let maximumPages = file.isWorkspaceDocument ? GoogleDriveRevisionMetadata.maximumWorkspacePages : 1
            var cursor = FolderCursor()
            var revisions: [GoogleDriveRevisionMetadata] = [], seen: Set<String> = []
            var more = false
            for index in 0..<maximumPages {
                try Task.checkCancellation()
                try checkVersionRead(read)
                var query: [URLQueryItem] = [
                    .init(name: "pageSize", value: String(limit)),
                    .init(name: "fields", value: "nextPageToken,revisions(\(fields))"),
                ]
                if let token = cursor.token { query.append(.init(name: "pageToken", value: token)) }
                let url = Self.driveURL("/drive/v3/files/\(file.id)/revisions", query: query)
                let body = try await send(url, grant: read.connection.grant, limit: GoogleDriveRevisionMetadata.maximumResponse)
                let response = try JSONDecoder().decode(GoogleDriveRevisionMetadata.Page.self, from: body)
                let batch = response.revisions ?? []
                guard batch.count <= limit, batch.allSatisfy({ seen.insert($0.id).inserted }) else {
                    throw GoogleDriveFailure.serviceUnavailable
                }
                revisions.append(contentsOf: batch)
                more = response.nextPageToken?.isEmpty == false
                guard more, index + 1 < maximumPages, let token = response.nextPageToken else { break }
                guard cursor.accepts(token) else { throw GoogleDriveFailure.serviceUnavailable }
                cursor = try cursor.next(token)
            }
            guard try await observeVersionFile(read) == file else { throw GoogleDriveFailure.changed }
            try await validateVersionRoute(read)
            let maximum = page.isSharedDriveBrowser ? Self.maximumBufferedDownloadBytes : Self.maximumDownloadBytes
            let eligible = revisions.filter {
                GoogleDriveDesktopPicker.validFileID($0.id)
                    && (!file.isWorkspaceDocument || $0.mimeType == nil || $0.mimeType == file.mimeType)
            }
            let ordered = file.isWorkspaceDocument ? eligible.sorted {
                (GoogleDriveTimestamp.parse($0.modifiedTime) ?? .distantPast) > (GoogleDriveTimestamp.parse($1.modifiedTime) ?? .distantPast)
            } : Array(eligible.reversed())
            let rows = ordered.map { revision in
                GoogleDriveSavedVersion(isCurrent: file.headRevisionID == revision.id,
                    canViewText: file.allowsText(from: revision), canDownload: file.allowsDownload(from: revision, through: maximum),
                    canKeepForever: file.allowsKeeping(revision), metadata: revision)
            }
            return .init(versions: rows, hasMoreResults: more || rows.count != revisions.count,
                file: file, page: page.id, session: read.generation)
        }
    }

    public func workspaceVersionPDFAddress(id: String, from history: GoogleDriveVersionHistory,
                                           in page: GoogleDriveFolderPage) async throws -> URL {
        guard history.session == generation, history.page == page.id else { throw GoogleDriveFailure.changed }
        guard history.canExportWorkspaceVersion, let version = history.versions.first(where: { $0.id == id }) else {
            throw GoogleDriveFailure.workspaceVersionPDFUnavailable
        }
        return try await withVersionRead(history.file.id, in: page) { read in
            let file = try await observeVersionFile(read)
            guard file == history.file else { throw GoogleDriveFailure.changed }
            let request = Self.driveURL("/drive/v3/files/\(file.id)/revisions/\(version.id)", query: [
                .init(name: "fields", value: GoogleDriveWorkspacePDFExport.fields)
            ])
            let bytes = try await send(request, grant: read.connection.grant, limit: 24 << 10)
            try checkVersionRead(read)
            guard let reply = try? JSONDecoder().decode(GoogleDriveWorkspacePDFExport.self, from: bytes),
                  let address = reply.address(for: file, revision: version) else {
                throw GoogleDriveFailure.workspaceVersionPDFUnavailable
            }
            guard try await observeVersionFile(read) == file else { throw GoogleDriveFailure.changed }
            try await validateVersionRoute(read)
            return address
        }
    }

    public func keepVersionForever(id: String, from history: GoogleDriveVersionHistory, in page: GoogleDriveFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> GoogleDriveVersionRetention {
        guard history.session == generation, page.id == history.page else { throw GoogleDriveFailure.changed }
        guard let version = history.versions.first(where: { $0.id == id && $0.canKeepForever }) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        return try await withVersionRead(history.file.id, in: page) { read in
            let file = try await observeVersionFile(read)
            guard file == history.file, file.allowsKeeping(version.metadata), await current() else { throw GoogleDriveFailure.changed }
            _ = try await observeDriveRevision(version, of: file, read: read)
            try await validateVersionRoute(read)
            guard try await observeVersionFile(read) == file else { throw GoogleDriveFailure.changed }
            _ = try await observeDriveRevision(version, of: file, read: read)
            guard await current() else { throw GoogleDriveFailure.changed }
            try checkVersionRead(read)
            var request = URLRequest(url: Self.driveURL("/drive/v3/files/\(file.id)/revisions/\(id)", query: [
                .init(name: "fields", value: GoogleDriveRevisionMetadata.fields),
            ]))
            request.httpMethod = "PATCH"
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["keepForever": true])
            let retained = version.metadata.retained
            do {
                let response = try await send(request, grant: read.connection.grant, limit: 4 << 10)
                guard try JSONDecoder().decode(GoogleDriveRevisionMetadata.self, from: response).matchesRevision(retained),
                      try await readDriveRevision(id, of: file, read: read).matchesRevision(retained) else { return .unconfirmed }
                let after = try await observeVersionFile(read)
                guard after.id == file.id, after.name.utf8.elementsEqual(file.name.utf8), after.mimeType == file.mimeType,
                      after.headRevisionID == file.headRevisionID, after.canKeepVersions else { return .unconfirmed }
                try await validateVersionRoute(read)
                return .keptForever
            } catch {
                // A request may have reached Drive. The next Version History
                // read can check the same revision without replaying it.
                return .unconfirmed
            }
        }
    }

    public func readTextVersion(id: String, from history: GoogleDriveVersionHistory, in page: GoogleDriveFolderPage)
        async throws -> GoogleDriveHistoricalText {
        try await readVersionText(id: id, from: history, in: page, includingCurrent: false).saved
    }

    public func copyEarlierVersion(id: String, from versions: GoogleDriveVersionHistory, in page: GoogleDriveFolderPage,
                                   named name: String, history: GoogleDriveCopyHistory,
                                   confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> GoogleDriveCopyOutcome {
        guard versions.session == generation, versions.page == page.id else { throw GoogleDriveFailure.changed }
        guard page.showsAccountDrive, !page.isSharedDriveBrowser, page.canAddChildren, versions.canCopyAsNewFile(id),
              let revision = versions.versions.first(where: { $0.id == id })
        else { throw GoogleDriveFailure.unsupportedItem }
        guard !name.utf8.elementsEqual(versions.file.name.utf8) else { throw GoogleDriveFailure.invalidCopyName }
        let copy = CheckedCopy(deadline: .now + .seconds(90), isCurrent: current, sourceIDs: [versions.file.id]) {
            [self] index, deadline in
            try await verifyVersionCopySource(revision, from: versions, in: page, readContents: index == 0, before: deadline)
        }
        return try await publishNewItem(.checkedFileCopy(copy, 0), named: name, on: page, history: history, requiringVacantName: true)
    }

    func verifyVersionCopySource(_ revision: GoogleDriveSavedVersion, from history: GoogleDriveVersionHistory,
                                         in page: GoogleDriveFolderPage, readContents: Bool,
                                         before deadline: ContinuousClock.Instant) async throws -> Data? {
        guard let live = connection, live.grant.access == .account, generation == history.session,
              pending != nil, ContinuousClock.now < deadline else { throw GoogleDriveFailure.changed }
        let target = try itemForRead(id: history.file.id, in: page, connection: live)
        let read = DriveVersionRead(source: .personal(target), connection: live, generation: history.session)
        try await validateVersionRoute(read)
        let file = try await observeVersionFile(read)
        guard file == history.file, file.canCopyEarlierVersions,
              file.allowsDownload(from: revision.metadata, through: GoogleDriveLocalUpload.maximumBytes)
        else { throw GoogleDriveFailure.changed }
        let retained = try await observeDriveRevision(revision, of: file, read: read)
        guard ContinuousClock.now < deadline else { throw GoogleDriveFailure.changed }
        let bytes = if readContents { try await readVersionMedia(retained, of: file, read: read) } else { nil as Data? }
        if readContents { _ = try await observeDriveRevision(revision, of: file, read: read) }
        guard try await observeVersionFile(read) == file, ContinuousClock.now < deadline else { throw GoogleDriveFailure.changed }
        try await validateVersionRoute(read)
        return bytes
    }

    public func compareTextVersion(id: String, from history: GoogleDriveVersionHistory, in page: GoogleDriveFolderPage)
        async throws -> GoogleDriveVersionComparison {
        let pair = try await readVersionText(id: id, from: history, in: page, includingCurrent: true)
        guard let current = pair.current else { throw GoogleDriveFailure.changed }
        return .init(saved: pair.saved, current: current)
    }

    public func prepareVersionDownload(id: String, from history: GoogleDriveVersionHistory, in page: GoogleDriveFolderPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        guard history.session == generation, page.id == history.page else { throw GoogleDriveFailure.changed }
        guard destination.isFileURL, let version = history.versions.first(where: { $0.id == id && $0.canDownload }),
              let count = version.byteCount else { throw GoogleDriveFailure.unsupportedItem }
        if count > Self.maximumBufferedDownloadBytes, stateDirectory == nil { throw GoogleDriveFailure.downloadStorageUnavailable }
        return try await withVersionRead(history.file.id, in: page) { read in
            defer { withExtendedLifetime(access) {} }
            let directory = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
                chosenCloudRoots: chosenCloudRoots)
            let name = destination.lastPathComponent
            try await operations.checkLocalDownloadDestinations(directory, names: [name])
            let file = try await observeVersionFile(read)
            guard file == history.file else { throw GoogleDriveFailure.changed }
            let revision = try await observeDriveRevision(version, of: file, read: read)
            guard await current() else { throw GoogleDriveFailure.changed }
            try checkVersionRead(read)
            let producer: CloudDownloadProducer
            if count > Self.maximumBufferedDownloadBytes, let stateDirectory {
                let body = try await stageVersion(revision, of: file, read: read, in: stateDirectory, receivedBytes: receivedBytes)
                producer = .init(staged: body, access: access)
            } else {
                producer = .init(body: try await readVersionMedia(revision, of: file, read: read), access: access)
            }
            return try await prepareLocalDownload(producer, in: directory, name: name, using: operations, before: {
                _ = try await observeDriveRevision(version, of: file, read: read)
                guard try await observeVersionFile(read) == file else { throw GoogleDriveFailure.changed }
                try await validateVersionRoute(read)
                guard await current() else { throw GoogleDriveFailure.changed }
                try checkVersionRead(read)
            }, after: {
                guard await current() else { throw GoogleDriveFailure.changed }
                try checkVersionRead(read)
            })
        }
    }

    func readVersionText(id: String, from history: GoogleDriveVersionHistory, in page: GoogleDriveFolderPage,
                                 includingCurrent: Bool) async throws -> (saved: GoogleDriveHistoricalText, current: TextDocumentValue?) {
        guard history.session == generation, page.id == history.page else {
            throw GoogleDriveFailure.changed
        }
        if includingCurrent && !history.canCompareCurrentText { throw GoogleDriveFailure.unsupportedItem }
        guard let version = history.versions.first(where: { $0.id == id && $0.canViewText }) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        return try await withVersionRead(history.file.id, in: page) { read in
            let file = try await observeVersionFile(read)
            guard file == history.file else { throw GoogleDriveFailure.changed }
            let before = try await observeDriveRevision(version, of: file, read: read)
            let bytes = try await readVersionMedia(before, of: file, read: read)
            let saved = try GoogleDriveHistoricalText(fileName: file.name, version: version, contents: TextDocumentValue.original(bytes))
            let text = includingCurrent ? try await readCurrentVersionText(file, read: read) : nil
            _ = try await observeDriveRevision(version, of: file, read: read)
            guard try await observeVersionFile(read) == file else { throw GoogleDriveFailure.changed }
            try await validateVersionRoute(read)
            return (saved, text)
        }
    }

    func readVersionMedia(_ revision: GoogleDriveRevisionMetadata, of file: GoogleDriveVersionFile,
                                  read: DriveVersionRead) async throws -> Data {
        guard let count = revision.byteCount, count <= Self.maximumBufferedDownloadBytes,
              let checksum = revision.md5Checksum else { throw GoogleDriveFailure.unsupportedItem }
        let bytes = try await send(Self.versionMediaURL(revision, of: file), grant: read.connection.grant, limit: count)
        try checkVersionRead(read)
        guard bytes.count == count,
              Insecure.MD5.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == checksum.lowercased() else {
            throw GoogleDriveFailure.changed
        }
        return bytes
    }

    func stageVersion(_ revision: GoogleDriveRevisionMetadata, of file: GoogleDriveVersionFile, read: DriveVersionRead,
                              in stateDirectory: URL, receivedBytes: (@Sendable (Int, Int) async -> Void)?) async throws
        -> ProviderStagedTransferBody {
        guard case .personal = read.source, let count = revision.byteCount, let md5 = revision.md5Checksum else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let spool = try await ProviderTransferSpool.openGoogleDrive(in: stateDirectory, expectedBytes: count,
            for: .retainedRevision(md5: md5.lowercased()))
        do {
            try checkVersionRead(read)
            var request = URLRequest(url: Self.versionMediaURL(revision, of: file))
            request.httpMethod = "GET"
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            try await transport.receiveMedia(authorized(request, grant: read.connection.grant), exactBytes: count) { data, offset in
                try await self.checkVersionRead(read)
                try await spool.append(data, offset: offset)
                let written = offset + data.count
                if written == count || (written >> 20) != (offset >> 20) { await receivedBytes?(written, count) }
            }
            try checkVersionRead(read)
            return try await spool.seal(expectedSHA256: nil)
        } catch {
            await spool.closeAndDrain()
            throw error
        }
    }

    static func versionMediaURL(_ revision: GoogleDriveRevisionMetadata, of file: GoogleDriveVersionFile) -> URL {
        driveURL("/drive/v3/files/\(file.id)/revisions/\(revision.id)", query: [.init(name: "alt", value: "media")])
    }

    func withVersionRead<Result: Sendable>(_ id: String, in page: GoogleDriveFolderPage,
        perform: (DriveVersionRead) async throws -> Result) async throws -> Result {
        if page.isSharedDriveBrowser {
            let read = try beginSharedDriveItemRead(id: id, in: page)
            defer { finishSharedDriveRead(read.scope) }
            guard read.selected.canBrowseSharedDriveVersions else { throw GoogleDriveFailure.unsupportedItem }
            let live = try await prepareConnection(read.scope.connection, generation: read.scope.generation)
            try requireSharedDriveRead(read.scope)
            let versions = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
            return try await perform(.init(source: .shared(read, folderVersions: versions), connection: live, generation: read.scope.generation))
        }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        let target = try itemForRead(id: id, in: page, connection: captured)
        guard target.item.canBrowseVersions && target.folder != nil else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        let read = DriveVersionRead(source: .personal(target), connection: live, generation: current)
        try await validateVersionRoute(read)
        return try await perform(read)
    }

    func checkVersionRead(_ read: DriveVersionRead) throws {
        switch read.source {
        case .personal(let target): try checkReadSelection(target, generation: read.generation)
        case .shared(let target, _): try requireSharedDriveRead(target.scope)
        }
    }

    func validateVersionRoute(_ read: DriveVersionRead) async throws {
        switch read.source {
        case .personal(let target):
            try await validateBrowserRoute(target.folder, connection: read.connection, generation: read.generation)
        case .shared(let target, let folderVersions):
            let live = try await observeSharedDrive(target.scope.shown.route.trail, grant: read.connection.grant) {
                try requireSharedDriveRead(target.scope)
            }
            guard live == folderVersions else { throw GoogleDriveFailure.changed }
        }
        try checkVersionRead(read)
    }

    func observeVersionMetadata(_ read: DriveVersionRead, use: MetadataUse = .versions) async throws -> Metadata {
        switch read.source {
        case .personal(let target):
            let file = try await observeReadItem(target, grant: read.connection.grant, for: use, generation: read.generation)
            guard file.canBrowseVersions, file.name.utf8.elementsEqual(target.item.name.utf8) else {
                throw GoogleDriveFailure.changed
            }
            return file
        case .shared(let target, _):
            let file = try await observeSharedDriveItem(target, grant: read.connection.grant,
                fields: Self.sharedDriveFileFields + ",headRevisionId")
            guard file.canBrowseSharedDriveVersions else { throw GoogleDriveFailure.changed }
            return file
        }
    }

    func observeVersionFile(_ read: DriveVersionRead) async throws -> GoogleDriveVersionFile {
        let file = try await observeVersionMetadata(read)
        guard let version = file.version, (1...128).contains(version.utf8.count) else { throw GoogleDriveFailure.changed }
        let head = file.headRevisionId.flatMap { GoogleDriveDesktopPicker.validFileID($0) ? $0 : nil }
        let mayKeepVersions: Bool, mayCopyVersions: Bool
        if case .personal(let target) = read.source, let page = target.folder?.page {
            let privateStoredFile = read.connection.grant.access == .account && page.namePrefix == nil && !page.starredOnly
                && file.hasPrivateCopyAccess && file.canDownloadStoredVersion
            mayKeepVersions = privateStoredFile && file.capabilities?.canModifyContent == true
                && !file.hasReadOnlyContent
            mayCopyVersions = privateStoredFile && page.canAddChildren && file.capabilities?.canCopy == true
        } else {
            mayKeepVersions = false
            mayCopyVersions = false
        }
        let text: GoogleDriveVersionFile.CurrentText?
        if head != nil, file.textRepresentation == .originalText, let revision = file.downloadableRevision {
            text = .init(bytes: revision.byteCount, sha256: revision.sha256)
        } else { text = nil }
        return .init(id: file.id, name: file.name, mimeType: file.mimeType, version: version, headRevisionID: head,
            canDownload: file.canDownloadStoredVersion,
            canExportWorkspaceVersion: read.connection.grant.access == .account && file.capabilities?.canDownload == true
                && GoogleDriveVersionFile.supportsWorkspaceHistory(for: file.mimeType),
            canKeepVersions: mayKeepVersions, canCopyEarlierVersions: mayCopyVersions, currentText: text)
    }

    func readCurrentVersionText(_ file: GoogleDriveVersionFile, read: DriveVersionRead) async throws -> TextDocumentValue {
        let metadata = try await observeVersionMetadata(read, use: .snapshot)
        guard metadata.version == file.version, metadata.name.utf8.elementsEqual(file.name.utf8),
              metadata.mimeType == file.mimeType, metadata.textRepresentation == .originalText,
              let revision = metadata.downloadableRevision, let sealed = file.currentText,
              revision.sha256 == sealed.sha256, revision.byteCount == sealed.bytes else { throw GoogleDriveFailure.changed }
        let data: Data
        switch read.source {
        case .personal(let target):
            (data, _) = try await readBlob(metadata, for: target, grant: read.connection.grant,
                generation: read.generation, maximum: Self.maximumTextBytes)
        case .shared(let target, _):
            guard target.selected.sharedDriveDownloadRevision == revision else { throw GoogleDriveFailure.changed }
            (data, _) = try await readSharedDriveMedia(target, matching: revision, grant: read.connection.grant)
        }
        return try TextDocumentValue.original(data)
    }

    func observeDriveRevision(_ version: GoogleDriveSavedVersion, of file: GoogleDriveVersionFile,
        read: DriveVersionRead) async throws -> GoogleDriveRevisionMetadata {
        let live = try await readDriveRevision(version.id, of: file, read: read)
        guard live.matchesRevision(version.metadata) else { throw GoogleDriveFailure.changed }
        return live
    }

    func readDriveRevision(_ id: String, of file: GoogleDriveVersionFile, read: DriveVersionRead)
        async throws -> GoogleDriveRevisionMetadata {
        let url = Self.driveURL("/drive/v3/files/\(file.id)/revisions/\(id)", query: [
            .init(name: "fields", value: GoogleDriveRevisionMetadata.fields),
        ])
        let response = try await send(url, grant: read.connection.grant, limit: 4 << 10)
        try checkVersionRead(read)
        return try JSONDecoder().decode(GoogleDriveRevisionMetadata.self, from: response)
    }

    public func readImageSnapshot(id: String, in page: GoogleDriveFolderPage? = nil,
                                  asWorkspacePDF: Bool = false) async throws -> GoogleDriveImageSnapshot {
        if let page, page.isSharedDriveBrowser {
            let read = try beginSharedDriveItemRead(id: id, in: page)
            defer { finishSharedDriveRead(read.scope) }
            let body: Data, item: Metadata, filename: String
            if asWorkspacePDF {
                (body, item) = try await readSharedDriveWorkspaceExport(read, as: "application/pdf", maximum: Self.maximumWorkspaceExportBytes)
                filename = "Google Drive.pdf"
            } else {
                guard read.selected.canPreviewImage, let revision = read.selected.sharedDriveDownloadRevision else {
                    throw GoogleDriveFailure.unsupportedItem
                }
                (body, item) = try await readSharedDriveBlob(read, matching: revision)
                filename = item.name
            }
            let preview = try await Self.decodeDriveImage(body, filename: filename)
            try requireSharedDriveRead(read.scope)
            return .init(item: item.sharedDriveListingItem(includingContent: true), preview: preview,
                pdf: RasterPDFSnapshot(bytes: body, preview: preview), workspacePDFBytes: asWorkspacePDF ? body : nil)
        }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        let target = try itemForRead(id: id, in: page, connection: captured)
        guard asWorkspacePDF ? target.item.canPreviewWorkspacePDF : target.item.canPreviewImage else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        let before = try await metadata(id, grant: connection.grant, in: target.parent)
        try checkFolderSelection(target.folder, generation: current)
        let body: Data, after: Metadata, filename: String
        if asWorkspacePDF {
            guard let selected = target.item.workspaceExportRevision, before.workspaceExportRevision == selected else {
                throw GoogleDriveFailure.changed
            }
            (body, after) = try await readWorkspaceExport(before, as: "application/pdf", grant: connection.grant, maximum: Self.maximumWorkspaceExportBytes) {
                try await observeReadItem(target, grant: connection.grant, generation: current)
            }
            guard after.workspaceExportRevision == selected else { throw GoogleDriveFailure.changed }
            filename = "Google Drive.pdf"
        } else {
            guard before.canPreviewImage, before.name == target.item.name else { throw GoogleDriveFailure.changed }
            guard before.sha256Checksum != nil else { throw GoogleDriveFailure.imageChecksumUnavailable }
            (body, after) = try await readBlob(before, for: target, grant: connection.grant,
                generation: current, maximum: Int(ArchiveImagePreview.maximumSourceBytes))
            guard after.canPreviewImage else { throw GoogleDriveFailure.changed }
            filename = after.name
        }
        let preview = try await Self.decodeDriveImage(body, filename: filename)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        return .init(item: after.item, preview: preview, pdf: RasterPDFSnapshot(bytes: body, preview: preview),
                     workspacePDFBytes: asWorkspacePDF ? body : nil)
    }

    public func readPreviewBytes(id: String, in page: GoogleDriveFolderPage? = nil, limit: Int = 25 * 1024 * 1024) async throws -> Data {
        if let page, page.isSharedDriveBrowser {
            let read = try beginSharedDriveItemRead(id: id, in: page)
            defer { finishSharedDriveRead(read.scope) }
            if read.selected.workspaceExportRevision != nil {
                let (body, _) = try await readSharedDriveWorkspaceExport(read, as: "application/pdf", maximum: Self.maximumWorkspaceExportBytes)
                try requireSharedDriveRead(read.scope)
                return body
            }
            guard let revision = read.selected.sharedDriveDownloadRevision else { throw GoogleDriveFailure.unsupportedItem }
            let (body, _) = try await readSharedDriveBlob(read, matching: revision)
            try requireSharedDriveRead(read.scope)
            return body
        }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.unsupportedItem }
        let target = try itemForRead(id: id, in: page, connection: captured)
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        let before = try await metadata(id, grant: connection.grant, in: target.parent)
        try checkFolderSelection(target.folder, generation: current)
        if target.item.canPreviewWorkspacePDF {
            let (body, _) = try await readWorkspaceExport(before, as: "application/pdf", grant: connection.grant, maximum: Self.maximumWorkspaceExportBytes) {
                try await observeReadItem(target, grant: connection.grant, generation: current)
            }
            try await validateBrowserRoute(target.folder, connection: connection, generation: current)
            return body
        }
        let (body, _) = try await readBlob(before, for: target, grant: connection.grant, generation: current, maximum: limit)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        return body
    }

    static func decodeDriveImage(_ body: Data, filename: String) async throws -> ArchiveImagePreview {
        let decode = Task.detached(priority: .userInitiated) {
            do { return try ArchiveImagePreview.decode(body, filename: filename, check: Task.checkCancellation) }
            catch is ArchiveImagePreviewFailure { throw GoogleDriveFailure.imagePreviewUnavailable }
        }
        return try await withTaskCancellationHandler { try await decode.value } onCancel: { decode.cancel() }
    }

    func readWorkspaceExport(_ before: Metadata, as mimeType: String, grant: Grant, maximum: Int,
                                     reobserve: () async throws -> Metadata) async throws -> (Data, Metadata) {
        guard before.capabilities?.canDownload == true, let version = before.version, !version.isEmpty else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let url = Self.driveURL("/drive/v3/files/" + before.id + "/export", query: [.init(name: "mimeType", value: mimeType)])
        let body = try await send(url, grant: grant, limit: maximum)
        let after = try await reobserve()
        guard after.capabilities?.canDownload == true, after.version == version,
              after.mimeType == before.mimeType, after.name == before.name else { throw GoogleDriveFailure.changed }
        return (body, after)
    }

    func readSharedDriveWorkspaceExport(_ read: SharedDriveItemRead, as mimeType: String,
                                               maximum: Int) async throws -> (Data, Metadata) {
        guard let selected = read.selected.workspaceExportRevision else { throw GoogleDriveFailure.unsupportedItem }
        let live = try await prepareConnection(read.scope.connection, generation: read.scope.generation)
        try requireSharedDriveRead(read.scope)
        let before = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
        let item = try await observeSharedDriveItem(read, grant: live.grant, fields: Self.sharedDriveFileFields)
        guard item.workspaceExportRevision == selected else { throw GoogleDriveFailure.changed }
        let result = try await readWorkspaceExport(item, as: mimeType, grant: live.grant, maximum: maximum) {
            try await observeSharedDriveItem(read, grant: live.grant, fields: Self.sharedDriveFileFields)
        }
        let after = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
        guard after == before, result.1.workspaceExportRevision == selected else { throw GoogleDriveFailure.changed }
        return result
    }

    /// Prepare one validated Workspace PDF and keep its source authority
    /// separate from the local received-file plan.
    public func prepareWorkspacePDFExport(id: String, in page: GoogleDriveFolderPage?, to url: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable) async throws -> ReceivedFilePlan {
        try await prepareWorkspaceExport(.pdf, id: id, in: page, to: url, using: operations,
            chosenCloudRoots: chosenCloudRoots, retaining: access)
    }

    public func prepareWorkspaceExport(_ format: GoogleDriveWorkspaceExport, id: String, in page: GoogleDriveFolderPage?, to url: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable) async throws -> ReceivedFilePlan {
        guard url.isFileURL, url.pathExtension.lowercased() == format.filenameExtension else { throw FileOperationFailure.invalidRequest }
        guard let captured = connection else { throw GoogleDriveFailure.changed }
        let current = generation
        func checkedRevision() throws -> WorkspaceExportRevision {
            let live = try requireConnection(captured.binding, generation: current)
            guard pending == nil else { throw GoogleDriveFailure.changed }
            let item: GoogleDriveSelectedItem
            if let page, page.isSharedDriveBrowser {
                guard let shown = displayedSharedDrivePage(page, for: live),
                      sharedDriveBrowsers[shown.route.location.browserID]?.pending == nil,
                      let listed = shown.page.items.first(where: { $0.id == id }) else { throw GoogleDriveFailure.changed }
                item = listed
            } else {
                item = try itemForRead(id: id, in: page, connection: live).item
            }
            guard let revision = item.workspaceExportRevision, format == .pdf || item.officeExport == format else {
                throw GoogleDriveFailure.unsupportedItem
            }
            return revision
        }
        let expected = try checkedRevision()
        let name = url.lastPathComponent
        let directory = try await operations.observeLocalPublicationDirectory(url.deletingLastPathComponent(), chosenCloudRoots: chosenCloudRoots)
        try await operations.checkLocalDownloadDestinations(directory, names: [name], observing: nil)
        guard try checkedRevision() == expected else { throw GoogleDriveFailure.changed }
        let body: Data
        if format == .pdf {
            let snapshot = try await readImageSnapshot(id: id, in: page, asWorkspacePDF: true)
            guard snapshot.item.workspaceExportRevision == expected, snapshot.preview.pdfPageCount != nil,
                  let bytes = snapshot.workspacePDFBytes else { throw GoogleDriveFailure.changed }
            body = bytes
        } else {
            body = try await readWorkspaceOfficeExport(format, id: id, in: page, expecting: expected)
            try await format.checkOfficePackage(body)
        }
        guard try checkedRevision() == expected else { throw GoogleDriveFailure.changed }
        let plan = try await operations.prepareLocalDownload(directory, name: name) { check in
            try check()
            return CloudDownloadProducer(body: body, access: access)
        }
        do {
            guard try checkedRevision() == expected else { throw GoogleDriveFailure.changed }
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }

    func readWorkspaceOfficeExport(_ format: GoogleDriveWorkspaceExport, id: String, in page: GoogleDriveFolderPage?,
        expecting expected: WorkspaceExportRevision) async throws -> Data {
        if let page, page.isSharedDriveBrowser {
            let read = try beginSharedDriveItemRead(id: id, in: page)
            defer { finishSharedDriveRead(read.scope) }
            guard read.selected.workspaceExportRevision == expected else { throw GoogleDriveFailure.changed }
            let result = try await readSharedDriveWorkspaceExport(read, as: format.mediaType, maximum: Self.maximumWorkspaceExportBytes)
            return result.0
        }
        guard let captured = connection, pending == nil else { throw GoogleDriveFailure.changed }
        let target = try itemForRead(id: id, in: page, connection: captured)
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        let live = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
        let before = try await observeReadItem(target, grant: live.grant, generation: current)
        guard before.workspaceExportRevision == expected else { throw GoogleDriveFailure.changed }
        let result = try await readWorkspaceExport(before, as: format.mediaType, grant: live.grant,
            maximum: Self.maximumWorkspaceExportBytes) {
            try await observeReadItem(target, grant: live.grant, generation: current)
        }
        guard result.1.workspaceExportRevision == expected else { throw GoogleDriveFailure.changed }
        try await validateBrowserRoute(target.folder, connection: live, generation: current)
        try checkReadSelection(target, generation: current)
        return result.0
    }

    /// Preflight the selected local destination before asking Drive for any
    /// bytes. The resulting plan holds that destination and the checked blob.
    public func inspectFolderDownload(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderDownload {
        try await withDownloadFolder(id: id, in: page) { source, root in
            let snapshot = try await captureDownloadTree(root, source: source, deadline: .now + .seconds(60))
            return .init(pageID: page.id, generation: source.generation, itemID: id, snapshot: snapshot)
        }
    }

    public func inspectFolderDuplicate(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderCopyReview {
        guard page.items.contains(where: { $0.id == id && page.allowsFolderDuplicate($0) }) else {
            throw GoogleDriveFailure.folderDuplicateUnavailable
        }
        return try await inspectPrivateFolderCopy(id: id, from: page, to: page)
    }

    public func inspectFolderCopyToOtherBrowser(id: String, from page: GoogleDriveFolderPage,
        to otherPage: GoogleDriveFolderPage) async throws -> GoogleDriveFolderCopyReview {
        guard page.items.contains(where: { $0.id == id && otherPage.allowsReceivingMyDriveFolderCopy($0, from: page) })
        else { throw GoogleDriveFailure.folderDuplicateUnavailable }
        return try await inspectPrivateFolderCopy(id: id, from: page, to: otherPage)
    }

    public func inspectFolderCopyToOtherAccount(id: String, from page: GoogleDriveFolderPage,
        to otherPage: GoogleDriveFolderPage, using receiver: GoogleDriveSession) async throws -> GoogleDriveFolderCopyReview {
        guard receiver !== self, let source = connection, source.grant.access == .account, let from = listing(for: page),
              from.page.items.contains(where: { $0.id == id && otherPage.allowsReceivingFolderCopyAcrossAccounts($0, from: page) })
        else { throw GoogleDriveFailure.folderDuplicateUnavailable }
        try await receiver.requireFolderCopyReceiver(from: source.account, in: otherPage)
        let original = try await inspectPrivateFolderSource(id: id, in: page)
        try await receiver.requireFolderCopyReceiver(from: source.account, in: otherPage)
        try checkFolderSelection(from, generation: original.generation)
        return .init(original: original, destinationPage: otherPage.id, requiresDifferentName: false)
    }

    func requireFolderCopyReceiver(from sourceAccount: String, in page: GoogleDriveFolderPage) throws {
        try requireDifferentCopyAccount(sourceAccount, in: page)
        guard listing(for: page) != nil else { throw GoogleDriveFailure.changed }
    }

    func inspectPrivateFolderCopy(id: String, from page: GoogleDriveFolderPage,
        to receiver: GoogleDriveFolderPage) async throws -> GoogleDriveFolderCopyReview {
        guard let from = listing(for: page), let to = listing(for: receiver), to.destination != nil,
              !(to.ancestors + [to.current]).contains(where: { $0.id == id }) else { throw GoogleDriveFailure.changed }
        let original = try await inspectPrivateFolderSource(id: id, in: page)
        try checkFolderSelection(to, generation: original.generation)
        return .init(original: original, destinationPage: receiver.id, requiresDifferentName: from.current.id == to.current.id)
    }

    func inspectPrivateFolderSource(id: String, in page: GoogleDriveFolderPage) async throws -> GoogleDriveFolderDownload {
        do {
            return try await withDownloadFolder(id: id, in: page) { source, root in
                let snapshot = try await captureDownloadTree(root, source: source, deadline: .now + .seconds(60),
                    requiringPrivateCopy: true, requiringCopyCapability: true)
                let files = snapshot.files.enumerated().map { index, file in
                    CloudUploadGroup.File(name: file.revision.name, bytes: file.revision.byteCount, source: index)
                }
                guard CloudUploadGroup.valid(files, minimum: 0, acceptsName: GoogleDriveCopyHistory.validName,
                    matches: { $0.utf8.elementsEqual($1.utf8) }) else { throw GoogleDriveFailure.folderDuplicateUnavailable }
                return GoogleDriveFolderDownload(pageID: page.id, generation: source.generation, itemID: id, snapshot: snapshot)
            }
        } catch GoogleDriveFailure.folderCopyToNextcloudUnavailable {
            throw GoogleDriveFailure.folderDuplicateUnavailable
        }
    }

    public func nextcloudFolderCopySource(id: String, in expected: GoogleDriveFolderPage, to destination: WebDAVFolderPage)
        async throws -> NextcloudIncomingFolderCopy {
        guard expected.items.contains(where: { $0.id == id && expected.allowsFolderCopyToNextcloud($0) }),
              destination.canCreateFolder, destination.canCreateFileCopy
        else { throw GoogleDriveFailure.folderCopyToNextcloudUnavailable }
        return try await withDownloadFolder(id: id, in: expected) { source, root in
            let snapshot = try await captureDownloadTree(root, source: source, deadline: .now + .seconds(60), requiringPrivateCopy: true)
            let files = snapshot.files.enumerated().map { index, file in
                CloudUploadGroup.File(name: file.revision.name, bytes: file.revision.byteCount, source: index)
            }
            guard CloudUploadGroup.valid(files, minimum: 0, acceptsName: WebDAVFolderIntent.validName,
                matches: WebDAVFolderIntent.matchesName) else { throw GoogleDriveFailure.folderCopyToNextcloudUnavailable }
            let captured = source.generation
            return .init(provider: .googleDrive, destinationPage: destination.id, files: files,
                recheck: { [self] member, deadline, current in
                    try await checkPrivateFolderSource(snapshot, id: id, in: expected,
                        generation: captured, member: member, deadline: deadline, confirming: current)
                }, name: root.name)
        }
    }

    public func oneDriveFileCopySource(id: String, in expected: GoogleDriveFolderPage, to destination: OneDrivePage,
        into child: OneDriveItem? = nil,
        confirming present: @escaping @MainActor @Sendable () -> Bool) async throws -> GoogleDriveOneDriveFileCopy {
        guard let connection, connection.grant.access == .account, destination.canCreateFolder,
              child.map(destination.canUploadIntoFolder) != false else { throw GoogleDriveFailure.changed }
        let selected = try itemForRead(id: id, in: expected, connection: connection)
        guard !selected.item.isFolder, expected.allowsCopyToOneDrive(selected.item), selected.folder?.current.browserLocation != nil,
              let revision = selected.item.downloadableRevision else { throw GoogleDriveFailure.unsupportedItem }
        let check = privateFileCopyCheck(selected, revision: revision, maximum: OneDriveUploadSelection.maximumBytes)
        _ = try await check(false, present)
        return .init(destinationPage: destination.id, destinationItem: child?.id, name: revision.name, check: check)
    }

    public func dropboxFileCopySource(id: String, in expected: GoogleDriveFolderPage, to destination: DropboxPage,
        confirming present: @escaping @MainActor @Sendable () -> Bool) async throws -> GoogleDriveDropboxFileCopy {
        guard let connection, connection.grant.access == .account, destination.allowsGoogleDriveFileCopy
        else { throw GoogleDriveFailure.changed }
        let selected = try itemForRead(id: id, in: expected, connection: connection)
        guard expected.allowsCopyToDropbox(selected.item), selected.folder?.current.browserLocation != nil,
              let revision = selected.item.downloadableRevision else { throw GoogleDriveFailure.unsupportedItem }
        let check = privateFileCopyCheck(selected, revision: revision, maximum: DropboxUploadSelection.maximumBytes)
        _ = try await check(false, present)
        return .init(destinationPage: destination.id, name: revision.name, check: check)
    }

    public func oneDriveWorkspaceOfficeCopySource(id: String, in expected: GoogleDriveFolderPage, to destination: OneDrivePage,
        confirming present: @escaping @MainActor @Sendable () -> Bool) async throws -> GoogleDriveOneDriveFileCopy {
        guard destination.canCreateFolder else { throw GoogleDriveFailure.changed }
        let copy = try await workspaceOfficePaneCopy(id: id, in: expected, maximum: OneDriveUploadSelection.maximumBytes, confirming: present)
        return .init(destinationPage: destination.id, destinationItem: nil, name: copy.name, check: copy.check,
            workspaceFormat: copy.format)
    }

    public func dropboxWorkspaceOfficeCopySource(id: String, in expected: GoogleDriveFolderPage, to destination: DropboxPage,
        confirming present: @escaping @MainActor @Sendable () -> Bool) async throws -> GoogleDriveDropboxFileCopy {
        guard destination.allowsGoogleDriveFileCopy else { throw GoogleDriveFailure.changed }
        let copy = try await workspaceOfficePaneCopy(id: id, in: expected, maximum: DropboxUploadSelection.maximumBytes, confirming: present)
        return .init(destinationPage: destination.id, name: copy.name, check: copy.check, workspaceFormat: copy.format)
    }

    public func nextcloudFileCopySource(id: String, in expected: GoogleDriveFolderPage, to destination: WebDAVFolderPage,
        exporting office: GoogleDriveWorkspaceExport? = nil,
        confirming present: @escaping @MainActor @Sendable () -> Bool) async throws -> GoogleDriveNextcloudFileCopy {
        guard let connection, connection.grant.access == .account, destination.canCreateFileCopy
        else { throw GoogleDriveFailure.changed }
        if let office {
            let copy = try await workspaceOfficePaneCopy(id: id, in: expected, maximum: 4 << 20, confirming: present)
            guard copy.format == office else { throw GoogleDriveFailure.changed }
            return .init(destinationPage: destination.id, name: copy.name, check: copy.check, workspaceFormat: copy.format)
        }
        let selected = try itemForRead(id: id, in: expected, connection: connection)
        guard expected.allowsCopyToNextcloud(selected.item), selected.folder?.current.browserLocation != nil,
              let revision = selected.item.downloadableRevision else { throw GoogleDriveFailure.unsupportedItem }
        let check = privateFileCopyCheck(selected, revision: revision, maximum: NextcloudUploadSource.maximumBytes)
        _ = try await check(false, present)
        return .init(destinationPage: destination.id, name: revision.name, check: check, workspaceFormat: nil)
    }

    typealias PaneOfficeCheck = @Sendable (Bool, @escaping @MainActor @Sendable () -> Bool) async throws -> Data?

    func workspaceOfficePaneCopy(id: String, in expected: GoogleDriveFolderPage, maximum: Int,
        confirming present: @escaping @MainActor @Sendable () -> Bool)
        async throws -> (name: String, format: GoogleDriveWorkspaceExport, check: PaneOfficeCheck) {
        guard let connection, connection.grant.access == .account else { throw GoogleDriveFailure.changed }
        let selected = try itemForRead(id: id, in: expected, connection: connection)
        guard expected.allowsWorkspaceOfficePaneCopy(selected.item), selected.folder?.current.browserLocation != nil,
              let format = selected.item.officeExport, let revision = selected.item.workspaceExportRevision
        else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation
        let check: PaneOfficeCheck = { [self] reading, stillSelected in
            try await checkWorkspaceOfficePaneCopy(selected, revision: revision, format: format, maximum: maximum,
                generation: current, reading: reading, confirming: stillSelected)
        }
        _ = try await check(false, present)
        let name = format.matchesFilename(revision.name) ? revision.name : revision.name + "." + format.filenameExtension
        return (name, format, check)
    }

    func checkWorkspaceOfficePaneCopy(_ selected: FileReadSelection, revision: WorkspaceExportRevision,
        format: GoogleDriveWorkspaceExport, maximum: Int, generation current: UUID,
        reading: Bool, confirming present: @escaping @MainActor @Sendable () -> Bool) async throws -> Data? {
        try checkReadSelection(selected, generation: current)
        guard pending == nil, let captured = connection, captured.grant.access == .account else { throw GoogleDriveFailure.changed }
        let operation = UUID()
        pending = operation
        defer { if pending == operation { pending = nil } }
        guard await present() else { throw GoogleDriveFailure.changed }
        let live = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(selected.folder, connection: live, generation: current)

        func observe() async throws -> Metadata {
            let file = try await observeReadItem(selected, grant: live.grant, for: .folderCopySource, generation: current)
            guard file.hasPrivateCopyAccess, file.workspaceExportRevision == revision,
                  file.name.utf8.elementsEqual(revision.name.utf8), await present() else { throw GoogleDriveFailure.changed }
            try checkReadSelection(selected, generation: current)
            try Task.checkCancellation()
            return file
        }

        let before = try await observe()
        guard reading else { return nil }
        let (bytes, _) = try await readWorkspaceExport(before, as: format.mediaType, grant: live.grant,
                                                      maximum: maximum, reobserve: observe)
        guard (1...maximum).contains(bytes.count) else { throw GoogleDriveFailure.workspaceExportUnavailable }
        try await format.checkOfficePackage(bytes, verifyingExpansion: 64 << 20)
        try await validateBrowserRoute(selected.folder, connection: live, generation: current)
        _ = try await observe()
        return bytes
    }

    func privateFileCopyCheck(_ selected: FileReadSelection, revision: DriveDownloadRevision, maximum: Int)
        -> @Sendable (Bool, @escaping @MainActor @Sendable () -> Bool) async throws -> Data? {
        let current = generation
        return { [self] read, ready in
            try await checkPrivateFileCopySource(selected, revision: revision, generation: current, maximum: maximum,
                reading: read, confirming: ready)
        }
    }

    func checkPrivateFileCopySource(_ selected: FileReadSelection, revision: DriveDownloadRevision, generation current: UUID,
        maximum: Int, reading: Bool, confirming present: @escaping @MainActor @Sendable () -> Bool) async throws -> Data? {
        try checkReadSelection(selected, generation: current)
        guard await present(), let captured = connection else { throw GoogleDriveFailure.changed }
        let live = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(selected.folder, connection: live, generation: current)
        func observe() async throws -> Metadata {
            let file = try await observeReadItem(selected, grant: live.grant, for: .folderCopySource, generation: current)
            guard file.hasPrivateCopyAccess, file.downloadableRevision == revision,
                  file.name.utf8.elementsEqual(revision.name.utf8), await present() else { throw GoogleDriveFailure.changed }
            try checkReadSelection(selected, generation: current)
            try Task.checkCancellation()
            return file
        }
        let before = try await observe()
        guard reading else { return nil }
        let (body, _) = try await readBlob(before, for: selected, grant: live.grant, generation: current, maximum: maximum)
        try await validateBrowserRoute(selected.folder, connection: live, generation: current)
        _ = try await observe()
        return body
    }

    public func oneDriveFolderCopySource(id: String, in expected: GoogleDriveFolderPage, to destination: OneDrivePage)
        async throws -> GoogleDriveOneDriveFolderCopy {
        guard destination.canUploadFolder, expected.items.contains(where: {
            $0.id == id && $0.isFolder && expected.allowsCopyToOneDrive($0)
        }) else { throw OneDriveFailure.invalidConnectedFolder }
        do {
            return try await withDownloadFolder(id: id, in: expected) { source, root in
                let childLimit = GoogleDriveOneDriveFolderCopy.maximumChildFolders
                let snapshot = try await captureDownloadTree(root, source: source, deadline: .now + .seconds(60),
                    requiringPrivateCopy: true, privateChildFolderLimit: childLimit)
                let directories: [GoogleDriveOneDriveFolderCopy.Directory] = try snapshot.folders.map { folder in
                    let name = folder == root ? nil : folder.name
                    let files: [CloudUploadGroup.File<Int>] = snapshot.files.enumerated().compactMap { index, file in
                        file.parent == folder ? CloudUploadGroup.File(name: file.revision.name, bytes: file.revision.byteCount, source: index) : nil
                    }
                    guard name.map(OneDriveSession.acceptsName) != false, files.allSatisfy({ $0.bytes > 0 }),
                          CloudUploadGroup.valid(files, minimum: 0,
                            acceptsName: OneDriveSession.acceptsName, matches: OneDrivePublicationIntent.matches)
                    else { throw OneDriveFailure.invalidConnectedFolder }
                    return .init(name: name, files: files)
                }
                let depth = directories.count > 1 ? 2 : 1
                guard OneDrivePublicationIntent.supportsFolderUpload(destination.folder, creatingLevels: depth)
                else { throw OneDriveFailure.invalidConnectedFolder }
                let captured = source.generation
                return .init(destinationPage: destination.id, name: root.name, directories: directories,
                    check: { [self] member, deadline, current in
                        do {
                            return try await checkPrivateFolderSource(snapshot, id: id, in: expected,
                                generation: captured, member: member, deadline: deadline,
                                privateChildFolderLimit: childLimit, confirming: current)
                        } catch GoogleDriveFailure.folderCopyToNextcloudUnavailable {
                            throw OneDriveFailure.invalidConnectedFolder
                        }
                    })
            }
        } catch GoogleDriveFailure.folderCopyToNextcloudUnavailable {
            throw OneDriveFailure.invalidConnectedFolder
        }
    }

    func checkPrivateFolderSource(_ snapshot: GoogleDriveFolderTreeSnapshot, id: String, in expected: GoogleDriveFolderPage,
        generation captured: UUID, member: Int?, deadline: ContinuousClock.Instant,
        requiringCopyCapability: Bool = false, privateChildFolderLimit: Int = 0,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data? {
        guard generation == captured, member.map(snapshot.files.indices.contains) != false, await current()
        else { throw GoogleDriveFailure.changed }
        return try await withDownloadFolder(id: id, in: expected) { source, root in
            try Task.checkCancellation()
            guard source.generation == captured, ContinuousClock.now < deadline, await current(),
                  try await captureDownloadTree(root, source: source, deadline: deadline, requiringPrivateCopy: true,
                    requiringCopyCapability: requiringCopyCapability, privateChildFolderLimit: privateChildFolderLimit) == snapshot,
                  await current() else { throw GoogleDriveFailure.changed }
            guard let member else { return nil }
            let bytes = try await readDownloadTreeFile(snapshot.files[member], source: source,
                requiringPrivateCopy: true, requiringCopyCapability: requiringCopyCapability)
            guard ContinuousClock.now < deadline, await current() else { throw GoogleDriveFailure.changed }
            return bytes
        }
    }

    public func prepareFolderDownload(_ download: GoogleDriveFolderDownload, in page: GoogleDriveFolderPage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection? = nil,
        progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedDirectoryPlan {
        guard destination.isFileURL, download.pageID == page.id, download.generation == generation else {
            throw GoogleDriveFailure.changed
        }
        return try await withDownloadFolder(id: download.itemID, in: page) { source, root in
            let name = destination.lastPathComponent
            let directory = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
                chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalFolderDownload(directory, name: name,
                longestPathBytes: download.snapshot.manifest.longestPathBytes, observing: directorySelection)
            let deadline = ContinuousClock.now + .seconds(60)
            func checkInventory() async throws {
                guard await current() else { throw GoogleDriveFailure.changed }
                guard try await captureDownloadTree(root, source: source, deadline: deadline) == download.snapshot else {
                    throw GoogleDriveFailure.changed
                }
            }
            try await checkInventory()
            var contents: [CloudDownloadProducer] = []
            for (index, file) in download.snapshot.files.enumerated() {
                guard await current() else { throw GoogleDriveFailure.changed }
                guard ContinuousClock.now < deadline else { throw GoogleDriveFailure.serviceUnavailable }
                let bytes = try await readDownloadTreeFile(file, source: source)
                contents.append(.init(body: bytes, access: access))
                await progress?(index + 1)
            }
            try await checkInventory()
            let producer = CloudFolderDownloadProducer(manifest: download.snapshot.manifest, contents: contents, access: access)
            let plan = try await operations.prepareLocalFolderDownload(directory, name: name) { check in
                try check()
                return producer
            }
            do {
                guard await current() else { throw GoogleDriveFailure.changed }
                try checkSearchVisit(source)
                return plan
            } catch {
                await operations.discardUnusedReceivedDirectory(plan)
                throw error
            }
        }
    }

    func withDownloadFolder<Value: Sendable>(id: String, in expected: GoogleDriveFolderPage,
        _ reader: (DriveNameSearch, GoogleDriveFolderTreeSnapshot.Folder) async throws -> Value) async throws -> Value {
        let source: DriveNameSearch, displayed: GoogleDriveFolderPage
        if expected.isSharedDriveBrowser {
            let read = try beginSharedDriveRead(in: expected)
            defer { finishSharedDriveRead(read) }
            let live = try await prepareConnection(read.connection, generation: read.generation)
            let root = try downloadRoot(id, in: read.shown.page)
            try requireSharedDriveRead(read)
            return try await reader(.shared(read, live), root)
        } else {
            guard let origin = listing(for: expected), origin.current.browserLocation != nil,
                  let captured = connection, captured.grant.access == .account else { throw GoogleDriveFailure.changed }
            displayed = origin.page
            let current = generation
            let live = try await prepareConnection(captured, generation: current)
            source = .personal(origin, live, generation: current)
        }
        let root = try downloadRoot(id, in: displayed)
        try checkSearchVisit(source)
        return try await reader(source, root)
    }

    func downloadRoot(_ id: String, in displayed: GoogleDriveFolderPage) throws -> GoogleDriveFolderTreeSnapshot.Folder {
        guard let item = displayed.items.first(where: { $0.id == id }), displayed.allowsFolderDownload(item),
              let version = item.folderDownloadVersion else { throw GoogleDriveFailure.folderDownloadUnavailable }
        return .init(trail: [.init(id: item.id, name: item.name)], version: version)
    }

    func captureDownloadTree(_ root: GoogleDriveFolderTreeSnapshot.Folder, source: DriveNameSearch,
        deadline: ContinuousClock.Instant, requiringPrivateCopy: Bool = false,
        requiringCopyCapability: Bool = false, privateChildFolderLimit: Int = 0) async throws -> GoogleDriveFolderTreeSnapshot {
        let limits = CloudFolderDownloadProducer.self
        let rowLimit = requiringPrivateCopy ? CloudUploadGroupReport.maximumFiles + privateChildFolderLimit
            : limits.maximumFiles + limits.maximumFolders
        let fileLimit = requiringPrivateCopy ? CloudUploadGroupReport.maximumFiles : limits.maximumFiles
        let fields = Self.downloadTreeFields + (requiringPrivateCopy ? ",ownedByMe,shared" : "")
        let unavailable: GoogleDriveFailure = requiringPrivateCopy ? .folderCopyToNextcloudUnavailable : .folderDownloadUnavailable
        var nodes: [DownloadTreeManifest.Node] = []
        var folders: [GoogleDriveFolderTreeSnapshot.Folder] = []
        var files: [GoogleDriveFolderTreeSnapshot.File] = []
        var remaining = CloudDownloadProducer.maximumBufferedBytes
        var knownIDs: Set<String> = [source.folder.id, root.id]

        func check() throws {
            try Task.checkCancellation()
            try checkSearchVisit(source)
            guard ContinuousClock.now < deadline else { throw GoogleDriveFailure.serviceUnavailable }
        }
        func checkFolder(_ folder: GoogleDriveFolderTreeSnapshot.Folder) async throws -> DriveSearchFolder {
            try check()
            let observed = try await observeSearchFolder(folder.trail, source: source, requiringPrivateCopy: requiringPrivateCopy)
            guard observed.id == folder.id, observed.name.utf8.elementsEqual(folder.name.utf8),
                  observed.versions.last == folder.version else { throw GoogleDriveFailure.changed }
            return observed
        }
        func visit(_ folder: GoogleDriveFolderTreeSnapshot.Folder, relative: [Data]) async throws {
            guard relative.count <= limits.maximumDepth, folders.count <= limits.maximumFolders,
                  source.depth + folder.trail.count <= Self.maximumFolderDepth else { throw unavailable }
            let before = try await checkFolder(folder)
            var cursor = FolderCursor(), rows: [Metadata] = []
            while true {
                try check()
                let page = try await listChildren(of: folder.id, constraints: [], fields: fields,
                    token: cursor.token, grant: source.grant, sharedDriveID: source.sharedDriveID)
                try check()
                guard page.incompleteSearch != true, let wire = page.files, rows.count + wire.count <= rowLimit else {
                    throw unavailable
                }
                let children = try Self.checkedChildren(page, of: folder.id, access: source.grant.access, sharedDrive: source.sharedDriveID)
                guard children.count == wire.count else { throw unavailable }
                rows += children
                guard let next = page.nextPageToken else { break }
                guard cursor.number < 2, cursor.accepts(next) else { throw unavailable }
                cursor = try cursor.next(next)
            }
            guard relative.count < limits.maximumDepth || rows.isEmpty else { throw unavailable }
            folders.append(folder)
            nodes.append(.init(components: relative, size: nil))
            for row in rows.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
                let name = Data(row.name.utf8)
                guard DownloadTreeManifest.localName(name) != nil, knownIDs.insert(row.id).inserted else {
                    throw unavailable
                }
                if requiringPrivateCopy, !row.hasPrivateCopyAccess { throw unavailable }
                let path = relative + [name]
                if row.isFolder, let version = row.sharedDriveVersion {
                    if requiringPrivateCopy, !relative.isEmpty || folders.count > privateChildFolderLimit { throw unavailable }
                    let trail = folder.trail + [.init(id: row.id, name: row.name)]
                    try await visit(.init(trail: trail, version: version), relative: path)
                } else {
                    guard files.count < fileLimit, let revision = row.downloadableRevision,
                          revision.byteCount <= remaining, row.sharedDriveVersion != nil,
                          !requiringCopyCapability || row.capabilities?.canCopy == true,
                          !requiringPrivateCopy || revision.byteCount <= CloudUploadGroupReport.maximumFileBytes else {
                        throw unavailable
                    }
                    remaining -= revision.byteCount
                    nodes.append(.init(components: path, size: UInt64(revision.byteCount)))
                    files.append(.init(id: row.id, parent: folder, revision: revision))
                }
            }
            guard try await checkFolder(folder) == before else { throw GoogleDriveFailure.changed }
        }
        try await visit(root, relative: [])
        guard let manifest = try? DownloadTreeManifest(nodes: nodes) else { throw unavailable }
        return .init(manifest: manifest, root: root, folders: folders, files: files)
    }

    func readDownloadTreeFile(_ file: GoogleDriveFolderTreeSnapshot.File, source: DriveNameSearch,
        requiringPrivateCopy: Bool = false, requiringCopyCapability: Bool = false) async throws -> Data {
        func validate() async throws {
            try checkSearchVisit(source)
            let parent = try await observeSearchFolder(file.parent.trail, source: source, requiringPrivateCopy: requiringPrivateCopy)
            guard parent.id == file.parent.id, parent.name.utf8.elementsEqual(file.parent.name.utf8),
                  parent.versions.last == file.parent.version else { throw GoogleDriveFailure.changed }
            let live: Metadata
            if let sharedDrive = source.sharedDriveID {
                let metadata = Self.fileURL(file.id, query: [.init(name: "supportsAllDrives", value: "true"),
                                                            .init(name: "fields", value: Self.downloadTreeFields)])
                let bytes = try await send(metadata, grant: source.grant, limit: 32 << 10)
                guard let value = try? JSONDecoder().decode(Metadata.self, from: bytes),
                      value.isVisible(to: .account), value.id == file.id, value.isChild(of: parent.id, inSharedDrive: sharedDrive)
                else { throw GoogleDriveFailure.changed }
                live = value
            } else {
                live = try await metadata(file.id, grant: source.grant, for: requiringPrivateCopy ? .folderCopySource : .snapshot,
                    in: parent.id)
            }
            try checkSearchVisit(source)
            if requiringPrivateCopy, !live.hasPrivateCopyAccess { throw GoogleDriveFailure.folderCopyToNextcloudUnavailable }
            guard live.downloadableRevision == file.revision, live.name.utf8.elementsEqual(file.revision.name.utf8),
                  !requiringCopyCapability || live.capabilities?.canCopy == true else {
                throw GoogleDriveFailure.changed
            }
        }
        try await validate()
        var query = [URLQueryItem(name: "alt", value: "media")]
        if source.sharedDriveID != nil { query.append(.init(name: "supportsAllDrives", value: "true")) }
        let media = Self.fileURL(file.id, query: query)
        let bytes = try await send(media, grant: source.grant, limit: file.revision.byteCount)
        guard bytes.count == file.revision.byteCount, Data(SHA256.hash(data: bytes)) == file.revision.digest else {
            throw GoogleDriveFailure.changed
        }
        try await validate()
        return bytes
    }

    public func prepareDownload(id: String, in page: GoogleDriveFolderPage? = nil, to url: URL,
                                using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                retaining access: any Sendable,
                                observing expectedParent: FileOperationSelection? = nil, stagingIn stateDirectory: URL? = nil,
                                receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> ReceivedFilePlan {
        guard let captured = connection, pending == nil, url.isFileURL else { throw GoogleDriveFailure.unsupportedItem }
        if let page, page.isSharedDriveBrowser {
            return try await prepareSharedDriveDownload(id: id, in: page, to: url, using: operations,
                chosenCloudRoots: chosenCloudRoots, retaining: access, observing: expectedParent)
        }
        let target = try itemForRead(id: id, in: page, connection: captured)
        guard let selected = target.item.downloadableRevision else { throw GoogleDriveFailure.unsupportedItem }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        defer { withExtendedLifetime(access) {} }
        let directory = try await operations.observeLocalPublicationDirectory(url.deletingLastPathComponent(), chosenCloudRoots: chosenCloudRoots)
        try await operations.checkLocalDownloadDestinations(directory, names: [url.lastPathComponent], observing: expectedParent)
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        return try await prepareDownloadFile(target, matching: selected, into: directory, name: url.lastPathComponent,
            using: operations, retaining: access, connection: connection, generation: current,
            stagingIn: stateDirectory, receivedBytes: receivedBytes)
    }

    func prepareSharedDriveDownload(id: String, in page: GoogleDriveFolderPage, to url: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing expectedParent: FileOperationSelection?) async throws -> ReceivedFilePlan {
        let read = try beginSharedDriveItemRead(id: id, in: page)
        defer { finishSharedDriveRead(read.scope); withExtendedLifetime(access) {} }
        guard let revision = read.selected.sharedDriveDownloadRevision else { throw GoogleDriveFailure.unsupportedItem }
        let directory = try await operations.observeLocalPublicationDirectory(url.deletingLastPathComponent(), chosenCloudRoots: chosenCloudRoots)
        let name = url.lastPathComponent
        try await operations.checkLocalDownloadDestinations(directory, names: [name], observing: expectedParent)
        let (body, _) = try await readSharedDriveBlob(read, matching: revision)
        let plan = try await operations.prepareLocalDownload(directory, name: name) { check in
            try check()
            return CloudDownloadProducer(body: body, access: access)
        }
        do {
            try requireSharedDriveRead(read.scope)
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }

    func readSharedDriveBlob(_ read: SharedDriveItemRead, matching revision: DriveDownloadRevision) async throws -> (Data, Metadata) {
        try requireSharedDriveRead(read.scope)
        let live = try await prepareConnection(read.scope.connection, generation: read.scope.generation)
        try requireSharedDriveRead(read.scope)
        let before = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
        try await checkSharedDriveBlob(read, matching: revision, grant: live.grant)
        let stored = try await readSharedDriveMedia(read, matching: revision, grant: live.grant)
        let after = try await observeSharedDrive(read.scope.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(read.scope) }
        guard before == after else { throw GoogleDriveFailure.changed }
        return stored
    }

    func checkSharedDriveBlob(_ read: SharedDriveItemRead, matching revision: DriveDownloadRevision, grant: Grant) async throws {
        let live = try await observeSharedDriveItem(read, grant: grant, fields: Self.sharedDriveFileFields)
        guard live.sharedDriveDownloadRevision == revision else { throw GoogleDriveFailure.changed }
    }

    func readSharedDriveMedia(_ read: SharedDriveItemRead, matching revision: DriveDownloadRevision,
                                      grant: Grant) async throws -> (Data, Metadata) {
        try requireSharedDriveRead(read.scope)
        let mediaURL = Self.fileURL(read.selected.id, query: [.init(name: "supportsAllDrives", value: "true"), .init(name: "alt", value: "media")])
        let body = try await send(mediaURL, grant: grant, limit: revision.byteCount)
        let latest = try await observeSharedDriveItem(read, grant: grant, fields: Self.sharedDriveFileFields)
        guard latest.sharedDriveDownloadRevision == revision, body.count == revision.byteCount,
              SHA256.hash(data: body).map({ String(format: "%02x", $0) }).joined() == revision.sha256 else {
            throw GoogleDriveFailure.changed
        }
        return (body, latest)
    }

    public static func downloadGroupBytes(_ items: [GoogleDriveSelectedItem]) -> Int? {
        guard (2...maximumDownloadGroupCount).contains(items.count), Set(items.map(\.id)).count == items.count else { return nil }
        var total = 0
        for item in items {
            guard let revision = item.downloadableRevision, GoogleDriveCopyHistory.validName(item.name),
                  revision.byteCount <= maximumBufferedDownloadBytes - total else { return nil }
            total += revision.byteCount
        }
        return total
    }

    /// Prepare all checked snapshots before a local file appears. Each plan
    /// owns one output and its own recorded Undo.
    public func prepareDownloads(ids: [String], in page: GoogleDriveFolderPage, to parent: URL,
                                 using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                 retaining access: any Sendable,
                                 observing expectedParent: FileOperationSelection? = nil) async throws -> [ReceivedFilePlan] {
        guard (2...Self.maximumDownloadGroupCount).contains(ids.count), Set(ids).count == ids.count, parent.isFileURL else {
            throw GoogleDriveFailure.unsupportedItem
        }
        if page.isSharedDriveBrowser {
            return try await prepareSharedDriveDownloads(ids, in: page, to: parent, using: operations,
                chosenCloudRoots: chosenCloudRoots, retaining: access, observing: expectedParent)
        }
        guard let captured = connection, pending == nil, let folder = listing(for: page),
              folder.current.browserLocation != nil else { throw GoogleDriveFailure.unsupportedItem }
        let targets = try ids.map { try itemForRead(id: $0, in: page, connection: captured) }
        let items = targets.map(\.item)
        guard Self.downloadGroupBytes(items) != nil else { throw GoogleDriveFailure.unsupportedItem }
        let downloads = try targets.map { target in
            guard let revision = target.item.downloadableRevision else { throw GoogleDriveFailure.unsupportedItem }
            return (target, revision)
        }
        let current = generation, attempt = UUID()
        pending = attempt
        defer { if pending == attempt { pending = nil } }
        defer { withExtendedLifetime(access) {} }
        let directory = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
        try await operations.checkLocalDownloadDestinations(directory, names: items.map(\.name), observing: expectedParent)
        let connection = try await prepareConnection(captured, generation: current)
        try await validateBrowserRoute(folder, connection: connection, generation: current)
        var plans: [ReceivedFilePlan] = []
        do {
            for (target, revision) in downloads {
                try checkFolderSelection(folder, generation: current)
                let plan = try await prepareDownloadFile(target, matching: revision, into: directory, name: target.item.name,
                    using: operations, retaining: access, connection: connection, generation: current)
                plans.append(plan)
            }
            for (target, revision) in downloads {
                let fresh = try await metadata(target.item.id, grant: connection.grant, in: target.parent)
                try checkFolderSelection(folder, generation: current)
                guard fresh.downloadableRevision == revision else { throw GoogleDriveFailure.changed }
            }
            try await validateBrowserRoute(folder, connection: connection, generation: current)
            try await operations.checkLocalDownloadDestinations(directory, names: items.map(\.name), observing: expectedParent)
            try checkFolderSelection(folder, generation: current)
            return plans
        } catch {
            for plan in plans { await operations.discardUnusedReceivedFile(plan) }
            throw error
        }
    }

    func prepareSharedDriveDownloads(_ ids: [String], in page: GoogleDriveFolderPage, to parent: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing expectedParent: FileOperationSelection?) async throws -> [ReceivedFilePlan] {
        let anchor = try beginSharedDriveRead(in: page)
        defer { finishSharedDriveRead(anchor); withExtendedLifetime(access) {} }
        let targets = try ids.map { try anchor.selecting($0) }
        let items = targets.map { $0.selected.sharedDriveListingItem(includingContent: true) }
        guard Self.downloadGroupBytes(items) != nil else { throw GoogleDriveFailure.unsupportedItem }
        let downloads = try zip(targets, items).map { target, item in
            guard let revision = item.downloadableRevision else { throw GoogleDriveFailure.unsupportedItem }
            return (target, revision)
        }
        let directory = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
        let names = items.map(\.name)
        try await operations.checkLocalDownloadDestinations(directory, names: names, observing: expectedParent)
        try requireSharedDriveRead(anchor)
        let live = try await prepareConnection(anchor.connection, generation: anchor.generation)
        try requireSharedDriveRead(anchor)
        let before = try await observeSharedDrive(anchor.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(anchor) }
        var plans: [ReceivedFilePlan] = []
        do {
            for (target, revision) in downloads {
                try await checkSharedDriveBlob(target, matching: revision, grant: live.grant)
                let (body, _) = try await readSharedDriveMedia(target, matching: revision, grant: live.grant)
                let plan = try await operations.prepareLocalDownload(directory, name: target.selected.name) { check in
                    try check()
                    return CloudDownloadProducer(body: body, access: access)
                }
                plans.append(plan)
            }
            try await operations.checkLocalDownloadDestinations(directory, names: names, observing: expectedParent)
            for (target, revision) in downloads {
                try await checkSharedDriveBlob(target, matching: revision, grant: live.grant)
            }
            let after = try await observeSharedDrive(anchor.shown.route.trail, grant: live.grant) { try requireSharedDriveRead(anchor) }
            guard before == after else { throw GoogleDriveFailure.changed }
            return plans
        } catch {
            for plan in plans { await operations.discardUnusedReceivedFile(plan) }
            throw error
        }
    }

    func prepareDownloadFile(_ target: FileReadSelection, matching selected: DriveDownloadRevision,
                                     into directory: LocalFilePublicationDirectory, name: String,
                                     using operations: RecoverableFileOperations, retaining access: any Sendable,
                                     connection: Connection, generation current: UUID, stagingIn stateDirectory: URL? = nil,
                                     receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> ReceivedFilePlan {
        let before = try await metadata(target.item.id, grant: connection.grant, in: target.parent)
        try checkFolderSelection(target.folder, generation: current)
        guard before.downloadableRevision == selected else { throw GoogleDriveFailure.changed }
        let producer: CloudDownloadProducer
        if selected.byteCount <= Self.maximumBufferedDownloadBytes {
            let (body, after) = try await readBlob(before, for: target, grant: connection.grant,
                generation: current, maximum: Self.maximumBufferedDownloadBytes)
            guard after.downloadableRevision == selected else { throw GoogleDriveFailure.changed }
            producer = .init(body: body, access: access)
        } else {
            guard let stateDirectory else { throw GoogleDriveFailure.downloadStorageUnavailable }
            let body = try await stageDownload(selected, id: before.id, target: target, connection: connection,
                generation: current, stateDirectory: stateDirectory, receivedBytes: receivedBytes)
            producer = .init(staged: body, access: access)
        }
        return try await prepareLocalDownload(producer, in: directory, name: name, using: operations, before: {
            try await validateBrowserRoute(target.folder, connection: connection, generation: current)
        }, after: {
            try checkFolderSelection(target.folder, generation: current)
        })
    }

    func prepareLocalDownload(_ producer: CloudDownloadProducer, in directory: LocalFilePublicationDirectory, name: String,
        using operations: RecoverableFileOperations, before: () async throws -> Void, after: () async throws -> Void)
        async throws -> ReceivedFilePlan {
        let plan: ReceivedFilePlan
        do {
            try await before()
            plan = try await operations.prepareLocalDownload(directory, name: name) { check in
                try check()
                return producer
            }
        } catch {
            await producer.closeAndDrain()
            throw error
        }
        do {
            try await after()
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }

    func stageDownload(_ revision: DriveDownloadRevision, id: String, target: FileReadSelection,
        connection: Connection, generation current: UUID, stateDirectory: URL,
        receivedBytes: (@Sendable (Int, Int) async -> Void)?) async throws -> ProviderStagedTransferBody {
        let spool = try await ProviderTransferSpool.openGoogleDrive(in: stateDirectory, expectedBytes: revision.byteCount)
        do {
            try checkFolderSelection(target.folder, generation: current)
            let mediaURL = Self.fileURL(id, query: [.init(name: "alt", value: "media")])
            var request = URLRequest(url: mediaURL)
            request.httpMethod = "GET"
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            try await transport.receiveMedia(authorized(request, grant: connection.grant), exactBytes: revision.byteCount) { data, offset in
                try await self.checkFolderSelection(target.folder, generation: current)
                try await spool.append(data, offset: offset)
                let written = offset + data.count
                if written == revision.byteCount || (written >> 20) != (offset >> 20) {
                    await receivedBytes?(written, revision.byteCount)
                }
            }
            try checkFolderSelection(target.folder, generation: current)
            let body = try await spool.seal(expectedSHA256: revision.sha256)
            let after = try await metadata(id, grant: connection.grant, in: target.parent)
            try checkFolderSelection(target.folder, generation: current)
            guard after.downloadableRevision == revision else { throw GoogleDriveFailure.changed }
            return body
        } catch {
            await spool.closeAndDrain()
            throw error
        }
    }

    func readBlob(_ before: Metadata, for target: FileReadSelection, grant: Grant, generation current: UUID,
                          maximum: Int) async throws -> (Data, Metadata) {
        guard let count = before.byteCount, (0...maximum).contains(count),
              let version = before.version, !version.isEmpty, before.capabilities?.canDownload == true else {
            throw GoogleDriveFailure.unsupportedItem
        }
        let body = try await send(Self.fileURL(before.id, query: [.init(name: "alt", value: "media")]), grant: grant, limit: count)
        let after = try await observeReadItem(target, grant: grant, generation: current)
        guard after.capabilities?.canDownload == true, after.name == before.name, after.version == version,
              after.mimeType == before.mimeType, after.size == before.size, after.sha256Checksum == before.sha256Checksum,
              body.count == count else { throw GoogleDriveFailure.changed }
        if let digest = before.sha256Checksum {
            let received = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
            guard received == digest.lowercased() else { throw GoogleDriveFailure.changed }
        }
        return (body, after)
    }

}
