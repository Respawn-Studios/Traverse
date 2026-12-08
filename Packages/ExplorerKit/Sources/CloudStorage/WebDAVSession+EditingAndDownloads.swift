import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
import ExplorerCore
import FileOperations
import Foundation


@_spi(ApplicationOwnership)
extension WebDAVSession {
    public func readText(_ item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> TextDocumentValue {
        let (connection, _, resource) = try checkedItem(item, in: expected)
        let body = try await run {
            try await connection.checkSearchScope(expected.folder)
            let body = try await connection.dav.readFile(resource, upTo: Self.maximumTextBytes, requiringFavorite: expected.folder.isFavorites)
            try await connection.checkSearchScope(expected.folder)
            return body
        }
        _ = try checkedItem(item, in: expected)
        do { return try TextDocumentValue.original(body) }
        catch { throw WebDAVFailure.unsupportedText }
    }

    public func validateTextSelection(_ item: WebDAVItem, in expected: WebDAVFolderPage) async throws {
        let (connection, _, file) = try checkedItem(item, in: expected)
        let binding = connection.dav.fileVersionBinding
        guard expected.folder.isFiles, file.canReadFile(upTo: Self.maximumTextBytes, binding: binding)
        else { throw WebDAVFailure.unsupportedText }
        try await run {
            let current = try await connection.dav.inspect(file.path, collection: false)
            guard file.matchesFileVersion(current, binding: binding) else { throw WebDAVFailure.changed }
        }
        _ = try checkedItem(item, in: expected)
    }

    public func readTextForEditing(_ item: WebDAVItem, in expected: WebDAVFolderPage) async throws
        -> (contents: TextDocumentValue, draft: WebDAVEditorDraft?) {
        try await readTextForDraft(item, in: expected, allowsOriginalSave: true)
    }

    func readTextForDraft(_ item: WebDAVItem, in expected: WebDAVFolderPage, allowsOriginalSave: Bool) async throws
        -> (contents: TextDocumentValue, draft: WebDAVEditorDraft?) {
        let (connection, row, file) = try checkedItem(item, in: expected)
        if expected.canCreateStandardRootFile, let root = expected.standardRootFolder, let parent = expected.observedFolder,
           file.canReadFile(upTo: Self.maximumTextBytes, binding: .pathAndStrongTag) {
            let bytes = try await run { try await connection.dav.readStandardRootDraft(file, at: root) }
            _ = try checkedItem(row, in: expected)
            guard let contents = try? TextDocumentValue.original(bytes) else { throw WebDAVFailure.unsupportedText }
            return (contents, .init(folder: expected.folder, parent: parent, file: file, digest: Data(SHA256.hash(data: bytes)),
                allowsOriginalSave: false, standardRoot: root))
        }
        if allowsOriginalSave, permitsOriginalSave(on: .openCloud), expected.allowsOpenCloudOriginalSave, let parent = expected.observedFolder,
           file.canUpdateOriginal(on: .openCloud), file.path.dropLast().elementsEqual(parent.path),
           WebDAVFolderIntent.validName(file.name) {
            let bytes: Data
            do { bytes = try await run { try await OpenCloudOriginalSave.readDraft(file, in: parent, using: connection.dav) } }
            catch WebDAVFailure.originalSaveUnavailable {
                return (try await readText(row, in: expected), nil)
            }
            _ = try checkedItem(row, in: expected)
            guard let contents = try? TextDocumentValue.original(bytes) else { throw WebDAVFailure.unsupportedText }
            return (contents, .init(folder: expected.folder, parent: parent, file: file, digest: WebDAVOriginalSaveIntent.digest(bytes)))
        }
        let ownCloud = connection.provider == .ownCloudServer && expected.canReceiveOwnCloudFileCopy
            && (allowsOriginalSave || expected.canDraftEarlierVersion(of: row))
        let originalSaveAllowed = allowsOriginalSave && (connection.provider != .ownCloudServer
            || permitsOriginalSave(on: .ownCloudServer) && file.canUpdateOriginal(on: .ownCloudServer))
        guard expected.canCreateFileCopy || ownCloud, let parent = expected.observedFolder,
              file.canReadOriginal(on: connection.provider), file.path.dropLast().elementsEqual(parent.path) else {
            return (try await readText(row, in: expected), nil)
        }
        let client = connection.dav
        let (body, bound) = try await run {
            if ownCloud, !(try await Self.matchesOwnedDraft(parent, file: file, using: client, requiresUpdate: originalSaveAllowed)) {
                guard allowsOriginalSave else { throw WebDAVFailure.changed }
                return (try await client.readFile(file, upTo: Self.maximumTextBytes), false)
            }
            try await Self.checkCopyParent(parent, using: client)
            let body = try await client.readFile(file, upTo: Self.maximumTextBytes,
                unsharedExport: ownCloud ? .ownCloudServer : .classic)
            try await Self.checkCopyParent(parent, using: client)
            if ownCloud {
                return (body, try await Self.matchesOwnedDraft(parent, file: file, using: client, requiresUpdate: originalSaveAllowed))
            }
            return (body, true)
        }
        _ = try checkedItem(row, in: expected)
        guard let contents = try? TextDocumentValue.original(body) else { throw WebDAVFailure.unsupportedText }
        return (contents, bound ? .init(folder: expected.folder, parent: parent, file: file,
            digest: Data(SHA256.hash(data: body)), allowsOriginalSave: originalSaveAllowed) : nil)
    }

    static func matchesOwnedDraft(_ parent: WebDAVResource, file: WebDAVResource, using client: WebDAVClient,
                                          requiresUpdate: Bool) async throws -> Bool {
        do {
            guard let folder = try await client.inspectOwnedClassicResource(parent.path, folder: true, on: .ownCloudServer),
                  parent.matchesFolder(folder), folder.canCreateChildFile,
                  let current = try await client.inspectOwnedClassicResource(file.path, folder: false, on: .ownCloudServer),
                  current.canReadOriginal(on: .ownCloudServer), !requiresUpdate || current.canUpdateOriginal(on: .ownCloudServer),
                  file.matchesFileVersion(current) else { return false }
            return true
        } catch WebDAVFailure.changed { return false }
    }

    public func readDraftOriginal(_ draft: WebDAVEditorDraft, in expected: WebDAVFolderPage) async throws -> TextDocumentValue {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard draft.showsCurrentOriginal(in: displayed) else { throw WebDAVFailure.changed }
        let bytes = try await run { try await draft.readCurrentOriginal(using: connection.dav) }
        _ = try checkedFolderPage(expected)
        guard let value = try? TextDocumentValue.original(bytes) else { throw WebDAVFailure.unsupportedText }
        return value
    }

    public func oneDriveCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage) throws -> WebDAVCopySource {
        try copySource(item, in: expected, upTo: OneDriveUploadSelection.maximumBytes)
    }

    public func amazonS3CopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage) throws -> WebDAVCopySource {
        guard expected.folder.provider == .nextcloud else { throw WebDAVFailure.unsupportedFile }
        return try copySource(item, in: expected, upTo: S3UploadSource.maximumBytes)
    }

    public func dropboxCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage) throws -> WebDAVCopySource {
        guard expected.folder.provider == .nextcloud else { throw WebDAVFailure.unsupportedFile }
        return try copySource(item, in: expected, upTo: DropboxUploadSelection.maximumBytes)
    }

    public func nextcloudCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage, to destination: WebDAVFolderPage)
        throws -> WebDAVCopySource {
        guard expected.canCopyToNextcloudFolder(item, destination: destination) else { throw WebDAVFailure.fileCopyUnavailable }
        return try copySource(item, in: expected, upTo: NextcloudUploadSource.maximumSingleFileBytes)
    }

    public func nextcloudFolderCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage, to destination: WebDAVFolderPage)
        async throws -> NextcloudFolderCopySource {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canCopyFolderToNextcloudFolder(item, destination: destination) else { throw WebDAVFailure.fileCopyUnavailable }
        return try await captureNextcloudFolderCopy(item, in: displayed, on: connection, destination: destination.id)
    }

    public func nextcloudFolderDuplicationSource(_ item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> NextcloudFolderCopySource {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canDuplicateNextcloudFolder(item) else { throw WebDAVFailure.fileCopyUnavailable }
        return try await captureNextcloudFolderCopy(item, in: displayed, on: connection, destination: displayed.id)
    }

    @_spi(ApplicationOwnership)
    public func oneDriveFolderCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage, to destination: OneDrivePage)
        async throws -> NextcloudOneDriveFolderCopy {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canCopyFolderToOneDrive(item), destination.canUploadFolder else { throw OneDriveFailure.changesUnavailable }
        let source: NextcloudFolderCopySource
        do {
            source = try await captureNextcloudFolderCopy(item, in: displayed, on: connection,
                destination: destination.id, maximumSubfolderDepth: 0)
        } catch WebDAVFailure.folderPaneCopyUnavailable {
            throw OneDriveFailure.invalidConnectedFolder
        }
        guard source.files.allSatisfy({ $0.bytes > 0 }),
              CloudUploadGroup.valid(source.files, minimum: 0, acceptsName: OneDrivePublicationIntent.validName,
                  matches: OneDrivePublicationIntent.matches) else { throw OneDriveFailure.invalidConnectedFolder }
        return .init(folder: source)
    }

    @_spi(ApplicationOwnership)
    public func dropboxFolderCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage, to destination: DropboxPage)
        async throws -> NextcloudFolderCopySource {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canCopyFolderToDropbox(item), destination.canCreateItems else { throw DropboxFailure.newItemsUnavailable }
        let source: NextcloudFolderCopySource
        do {
            source = try await captureNextcloudFolderCopy(item, in: displayed, on: connection,
                destination: destination.id, maximumSubfolderDepth: 0)
        } catch WebDAVFailure.folderPaneCopyUnavailable {
            throw DropboxFailure.invalidUploadFolder
        }
        guard CloudUploadGroup.valid(source.files, minimum: 0,
            acceptsName: { DropboxSession.acceptsNewName($0, kind: .uploadedFile) }, matches: DropboxPublicationIntent.matchesName)
        else { throw DropboxFailure.invalidUploadFolder }
        return source
    }

    @_spi(ApplicationOwnership)
    public func googleDriveFolderCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage, to destination: GoogleDriveFolderPage)
        async throws -> NextcloudFolderCopySource {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canCopyFolderToGoogleDrive(item), destination.canReceiveConnectedCopy else {
            throw WebDAVFailure.folderPaneCopyUnavailable
        }
        let source = try await captureNextcloudFolderCopy(item, in: displayed, on: connection,
            destination: destination.id, maximumSubfolderDepth: 0)
        guard source.logicalBytes <= 16 << 20,
              CloudUploadGroup.valid(source.files, minimum: 0, acceptsName: GoogleDriveCopyHistory.validName,
                matches: { $0.utf8.elementsEqual($1.utf8) }) else { throw WebDAVFailure.folderPaneCopyUnavailable }
        return source
    }

    func captureNextcloudFolderCopy(_ item: WebDAVItem, in displayed: WebDAVFolderPage, on connection: Connection,
                                            destination: UUID, maximumSubfolderDepth: Int = 1) async throws -> NextcloudFolderCopySource {
        guard let selected = displayed.downloadFolderResources(for: item) else { throw WebDAVFailure.fileCopyUnavailable }
        let snapshot = try await run {
            try await connection.dav.captureFolderDownload(selected.folder, in: selected.parent, scope: .unshared(.classic),
                allowingStaging: false, maximumSubfolderDepth: maximumSubfolderDepth)
        }
        _ = try checkedFolderPage(displayed)
        let files = snapshot.files.compactMap { file -> CloudUploadGroup.File<WebDAVResource>? in
            guard let count = file.byteCount, (0...Int64(CloudUploadGroupReport.maximumFileBytes)).contains(count) else { return nil }
            return .init(name: file.name, bytes: Int(count), source: file)
        }
        let subfolders = snapshot.collections.dropFirst()
        guard subfolders.count <= NextcloudFolderCopySource.maximumSubfolders,
              subfolders.allSatisfy({ WebDAVFolderIntent.validName($0.name) && $0.path.dropLast().elementsEqual(snapshot.folder.path) }),
              files.count == snapshot.files.count, files.count <= CloudUploadGroupReport.maximumFiles,
              files.allSatisfy({ Self.acceptsFileCopyName($0.name) })
        else { throw WebDAVFailure.folderPaneCopyUnavailable }
        return .init(session: self, page: displayed, item: item, destinationPage: destination,
            maximumSubfolderDepth: maximumSubfolderDepth, snapshot: snapshot, files: files)
    }

    enum FolderCopyRead: Sendable { case none, all, file(Int) }

    func checkedNextcloudFolderCopy(_ source: NextcloudFolderCopySource, reading: FolderCopyRead, inWriter: Bool,
        boundary: ContinuousClock.Instant, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> [Data] {
        let (connection, displayed) = try checkedFolderPage(source.page)
        guard source.session === self, let selected = displayed.downloadFolderResources(for: source.item) else {
            throw WebDAVFailure.changed
        }
        let client = connection.dav
        let check: @Sendable () async throws -> [Data] = {
            func requireCurrent() async throws {
                try Task.checkCancellation()
                guard await current(), ContinuousClock.now < boundary else { throw WebDAVFailure.changed }
            }
            func recheck() async throws {
                try await requireCurrent()
                let fresh = try await client.captureFolderDownload(selected.folder, in: selected.parent, scope: .unshared(.classic),
                    allowingStaging: false, maximumSubfolderDepth: source.maximumSubfolderDepth)
                guard source.snapshot.matches(fresh) else { throw WebDAVFailure.changed }
                try await requireCurrent()
            }
            try await recheck()
            let indices: Range<Int>
            switch reading {
            case .none: return []
            case .all: indices = source.files.indices
            case .file(let index):
                guard source.files.indices.contains(index) else { throw WebDAVFailure.changed }
                indices = index..<(index + 1)
            }
            var contents: [Data] = []
            for index in indices {
                try await requireCurrent()
                let file = source.files[index]
                let bytes = try await client.readFile(file.source, upTo: file.bytes, unsharedExport: .classic, confirming: current)
                guard bytes.count == file.bytes else { throw WebDAVFailure.changed }
                contents.append(bytes)
            }
            try await recheck()
            return contents
        }
        // A duplicate already owns this session's one mutation slot.
        let result = if inWriter { try await check() } else { try await run(check) }
        _ = try checkedFolderPage(source.page)
        return result
    }

    func copySource(_ item: WebDAVItem, in expected: WebDAVFolderPage, upTo limit: Int) throws -> WebDAVCopySource {
        let (_, page) = try checkedFolderPage(expected)
        guard let resources = page.copyResources(for: item, upTo: limit), let bytes = resources.file.byteCount else {
            throw WebDAVFailure.unsupportedFile
        }
        return .init(session: self, page: page, item: item, byteCount: Int(bytes))
    }

    func readConnectedCopy(_ source: WebDAVCopySource) async throws -> Data {
        guard !source.requiresNextcloudCopyStaging else { throw WebDAVFailure.uploadStagingUnavailable }
        let (connection, page) = try checkedFolderPage(source.page)
        guard let resources = page.copyResources(for: source.item, upTo: source.byteCount),
              resources.file.byteCount == Int64(source.byteCount) else { throw WebDAVFailure.changed }
        let bytes = try await run {
            try await Self.checkCopyParent(resources.parent, using: connection.dav)
            let bytes = try await connection.dav.readFile(resources.file, upTo: source.byteCount, unsharedExport: .classic)
            try await Self.checkCopyParent(resources.parent, using: connection.dav)
            return bytes
        }
        _ = try checkedFolderPage(source.page)
        return bytes
    }

    func stageConnectedNextcloudCopy(_ source: WebDAVCopySource, into spool: ProviderTransferSpool,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        receivedBytes: @escaping @Sendable (Int, Int) async -> Void) async throws -> ProviderStagedTransferBody {
        let (connection, page) = try checkedFolderPage(source.page)
        guard source.requiresNextcloudCopyStaging,
              let resources = page.copyResources(for: source.item, upTo: NextcloudUploadSource.maximumSingleFileBytes),
              resources.file.byteCount == Int64(source.byteCount) else { throw WebDAVFailure.changed }
        let staged = try await run {
            try await connection.dav.receiveCheckedFile(resources.file, in: resources.parent, into: spool,
                scope: .classic, whileCurrent: current, receivedBytes: receivedBytes)
            return try await spool.seal(expectedSHA256: nil)
        }
        _ = try checkedFolderPage(source.page)
        return staged
    }

    func checkConnectedCopy(_ source: WebDAVCopySource) async throws {
        let (connection, page) = try checkedFolderPage(source.page)
        guard let resources = page.copyResources(for: source.item, upTo: source.byteCount),
              resources.file.byteCount == Int64(source.byteCount) else { throw WebDAVFailure.changed }
        try await run {
            try await Self.checkCopyParent(resources.parent, using: connection.dav)
            let file = try await connection.dav.inspect(resources.file.path, collection: false)
            guard file.canExportUnsharedFile, resources.file.matchesFileVersion(file) else { throw WebDAVFailure.changed }
        }
        _ = try checkedFolderPage(source.page)
    }

    static func checkCopyParent(_ parent: WebDAVResource, using dav: WebDAVClient) async throws {
        let current = try await dav.inspect(parent.path, collection: true)
        guard current.isIdentifiedUnsharedFolder, parent.matchesFolder(current) else { throw WebDAVFailure.changed }
    }

    public func sharingDetails(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> NextcloudSharingDetails {
        let (connection, resource) = try nextcloudSharingSource(for: item, in: expected)
        let report = try await run { try await connection.dav.inspectNextcloudSharing(resource) }
        _ = try checkedFolderPage(expected)
        return report
    }

    public func nextcloudComments(for item: WebDAVItem, in expected: WebDAVFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> NextcloudComments {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, let source = page.nextcloudFileReportSource(for: item)
        else { throw WebDAVFailure.commentsUnavailable }
        let report = try await run {
            try await connection.dav.nextcloudComments(for: source.selected, in: source.parent, confirming: current)
        }
        _ = try checkedFolderPage(expected)
        return report
    }

    public func nextcloudItemActivity(for item: WebDAVItem, in expected: WebDAVFolderPage,
                                     confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> NextcloudItemActivity {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, let source = page.nextcloudFileReportSource(for: item)
        else { throw WebDAVFailure.itemActivityUnavailable }
        let report = try await run {
            try await connection.dav.nextcloudItemActivity(for: source.selected, in: source.parent, confirming: current)
        }
        _ = try checkedFolderPage(expected)
        return report
    }

    public func postNextcloudComment(_ message: String, on item: WebDAVItem, in expected: WebDAVFolderPage,
        confirming submit: @escaping @MainActor @Sendable () -> Bool) async throws -> NextcloudComments.PostOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, page.canPostNextcloudComment(on: item),
              let source = page.nextcloudFileReportSource(for: item) else { throw WebDAVFailure.commentsUnavailable }
        return try await run(deliveringSettlement: true) {
            try await connection.dav.postNextcloudComment(message, for: source.selected, in: source.parent, confirming: submit)
        }
    }

    public func classicPublicLinkChoices(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> ClassicPublicLinkChoices {
        let (connection, page) = try checkedFolderPage(expected)
        guard let resource = page.classicPublicLinkResource(for: item) else { throw WebDAVFailure.sharingUnavailable }
        let links = try await run { try await connection.dav.classicPublicLinks(for: resource, on: connection.provider) }
        _ = try checkedFolderPage(expected)
        return .init(links, pageID: expected.id, itemID: item.id)
    }

    public func classicPublicLink(_ choice: UUID, from choices: ClassicPublicLinkChoices, for item: WebDAVItem,
                                  in expected: WebDAVFolderPage) async throws -> URL {
        guard choices.pageID == expected.id, choices.itemID == item.id,
              let link = choices.entries.first(where: { $0.id == choice })?.link else { throw WebDAVFailure.changed }
        let (connection, page) = try checkedFolderPage(expected)
        guard let resource = page.classicPublicLinkResource(for: item) else { throw WebDAVFailure.sharingUnavailable }
        let current = try await run { try await connection.dav.classicPublicLinks(for: resource, on: connection.provider) }
        _ = try checkedFolderPage(expected)
        guard current.contains(link) else { throw WebDAVFailure.changed }
        return link.address
    }

    func nextcloudSharingSource(for item: WebDAVItem, in expected: WebDAVFolderPage) throws -> (Connection, WebDAVResource) {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, page.folder.isFiles,
              let row = page.items.first(where: { $0.id == item.id }), let resource = row.resource,
              resource.path.dropLast().elementsEqual(page.folder.path), resource.nextcloudBrowserFileID != nil
        else { throw WebDAVFailure.sharingUnavailable }
        return (connection, resource)
    }

    public func openCloudSharingDetails(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> OpenCloudReportedSharing {
        let (connection, page) = try checkedFolderPage(expected)
        guard let resources = page.openCloudSharingResources(for: item) else { throw WebDAVFailure.sharingUnavailable }
        let details = try await run { try await connection.dav.inspectOpenCloudSharing(resources.selected, parent: resources.parent) }
        _ = try checkedFolderPage(expected)
        return details
    }

    public func readImage(_ item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> CloudRasterSnapshot {
        let (connection, row, resource) = try checkedItem(item, in: expected)
        guard row.canPreviewImage else { throw ArchiveImagePreviewFailure.invalidImage }
        let snapshot = try await run {
            try await connection.checkSearchScope(expected.folder)
            let bytes = try await connection.dav.readFile(resource, upTo: CloudRasterSnapshot.maximumBytes,
                requiringFavorite: expected.folder.isFavorites)
            try await connection.checkSearchScope(expected.folder)
            return try await CloudRasterSnapshot.decode(bytes, named: row.name)
        }
        _ = try checkedItem(item, in: expected)
        return snapshot
    }

    public func readPreviewBytes(_ item: WebDAVItem, in expected: WebDAVFolderPage, limit: Int = 25 * 1024 * 1024) async throws -> Data {
        let (connection, _, resource) = try checkedItem(item, in: expected)
        let bytes = try await run {
            try await connection.checkSearchScope(expected.folder)
            return try await connection.dav.readFile(resource, upTo: limit, requiringFavorite: expected.folder.isFavorites)
        }
        _ = try checkedItem(item, in: expected)
        return bytes
    }

    public func versionHistory(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> WebDAVVersionHistory {
        let (connection, selected, resource) = try checkedItem(item, in: expected)
        guard expected.canBrowseVersions(of: selected) else {
            throw WebDAVFailure.versionHistoryUnavailable
        }
        let report = try await run { try await connection.dav.listVersions(of: resource, on: connection.provider) }
        _ = try checkedItem(item, in: expected)
        let staging: WebDAVUnsharedExport? = if connection.provider != .ownCloudServer,
            let scope = connection.stagedDownloadScope, let parent = expected.observedFolder,
            scope.admitsFolder(parent), scope.admitsFile(resource), connection.provider == .nextcloud || !report.isIncomplete { scope }
        else { nil }
        return .init(fileName: selected.name, versions: report.rows, isIncomplete: report.isIncomplete,
                     canCompare: selected.canReadText, labelBefore: expected.canLabelNextcloudVersions(of: selected) ? resource.modifiedAt : nil,
                     stagedDownloadScope: staging,
                     itemID: selected.id, pageID: expected.id)
    }

    public func labelNextcloudVersion(id: String, from history: WebDAVVersionHistory, in expected: WebDAVFolderPage,
        as label: String, recording records: NextcloudVersionLabelHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> NextcloudVersionLabelOutcome {
        let (connection, file, version) = try checkedVersion(id, from: history, in: expected, upTo: .max)
        guard expected.canReviewNextcloudVersionLabels, let selected = expected.items.first(where: { $0.id == history.itemID }),
              expected.canLabelNextcloudVersions(of: selected), history.canLabel(version), connection.provider == .nextcloud,
              let parent = expected.observedFolder, let parentID = parent.fileID, let parentInstance = parent.instanceFileID,
              let fileID = file.fileID, let instance = file.instanceFileID, let tag = version.etag, let bytes = version.byteCount,
              file.modifiedAt.map({ version.timestamp < $0 }) == true, NextcloudVersionLabelHistory.acceptsLabel(label)
        else { throw WebDAVFailure.versionLabelUnavailable }
        let after = NextcloudVersionLabelIntent.digest(label), before = version.label.map(NextcloudVersionLabelIntent.digest)
        guard before != after else { throw WebDAVFailure.versionLabelUnavailable }
        let client = connection.dav
        let intent = NextcloudVersionLabelIntent(formatVersion: 1, id: UUID(),
            account: try WebDAVFolderIntent.accountBinding(client, provider: .nextcloud), folder: parent.path,
            parentID: parentID, parentInstance: parentInstance, name: history.fileName, fileID: fileID, instance: instance,
            revision: version.id, revisionTag: tag, byteCount: bytes, before: before, after: after)
        try intent.validate()
        return try await run(deliveringSettlement: true) {
            @Sendable func requireOriginalLabel() async throws {
                guard let observed = try await client.inspectNextcloudVersionLabel(intent, matching: file),
                      observed.label.map(NextcloudVersionLabelIntent.digest) == before, await current() else { throw WebDAVFailure.changed }
            }
            guard await current() else { throw WebDAVFailure.changed }
            try await requireOriginalLabel()
            let held = try await records.add(intent)
            defer { withExtendedLifetime(held) {} }
            var submitted = false
            do {
                try await requireOriginalLabel()
                let request = try client.nextcloudVersionLabelRequest(label, for: intent)
                try Task.checkCancellation()
                submitted = true
                let accepted = try await client.submitNextcloudVersionLabel(request, for: intent)
                if !accepted {
                    return (try? await records.retire(held)) != nil ? .changed : .notSubmittedWithLocalRecord
                }
                guard let confirmed = try await client.inspectNextcloudVersionLabel(intent, matching: file),
                      confirmed.label.map(NextcloudVersionLabelIntent.digest) == after else { return .needsReview }
                return (try? await records.retire(held)) != nil ? .verified : .verifiedWithLocalRecord
            } catch {
                if submitted { return .needsReview }
                let retired = await Task.detached(priority: .utility) {
                    do { try await records.retire(held); return true }
                    catch { return false }
                }.value
                if !retired { return .notSubmittedWithLocalRecord }
                throw error
            }
        }
    }

    public func pendingNextcloudVersionLabels(in expected: WebDAVFolderPage, history: NextcloudVersionLabelHistory)
        async throws -> [NextcloudVersionLabelReview] {
        let (_, page, account) = try checkedNextcloudVersionLabelPage(expected)
        let records = try await history.pending(account: account)
        _ = try checkedNextcloudVersionLabelPage(expected)
        return page.folder.isRoot ? records : records.filter { $0.intent.folder == page.folder.path }
    }

    public func checkNextcloudVersionLabel(_ review: NextcloudVersionLabelReview, in expected: WebDAVFolderPage,
        history: NextcloudVersionLabelHistory) async throws -> NextcloudVersionLabelReviewState {
        let (connection, page, account) = try checkedNextcloudVersionLabelPage(expected)
        let intent = review.intent
        guard intent.account == account else { throw WebDAVFailure.changed }
        guard page.folder.path == intent.folder else { return .openOriginalFolder }
        guard page.observedFolder.map(intent.matchesParent) == true else { return .originalUnavailable }
        let outcome: NextcloudVersionLabelReviewState = try await run {
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            do {
                guard let version = try await connection.dav.inspectNextcloudVersionLabel(intent) else { return .originalUnavailable }
                return version.label.map(NextcloudVersionLabelIntent.digest) == intent.after ? .matchingLabel : .differentLabel
            } catch WebDAVFailure.changed { return .originalUnavailable }
        }
        _ = try checkedNextcloudVersionLabelPage(expected)
        return outcome
    }

    public func clearNextcloudVersionLabel(_ review: NextcloudVersionLabelReview, in expected: WebDAVFolderPage,
        history: NextcloudVersionLabelHistory) async throws {
        let (_, page, account) = try checkedNextcloudVersionLabelPage(expected)
        guard review.intent.account == account, page.folder.isRoot || page.folder.path == review.intent.folder
        else { throw WebDAVFailure.changed }
        try await run {
            let held = try await history.reserve(review)
            try Task.checkCancellation()
            try await history.retire(held)
        }
    }

    func checkedNextcloudVersionLabelPage(_ expected: WebDAVFolderPage) throws -> (Connection, WebDAVFolderPage, Data) {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, page.canReviewNextcloudVersionLabels else { throw WebDAVFailure.versionLabelUnavailable }
        return (connection, page, try WebDAVFolderIntent.accountBinding(connection.dav, provider: .nextcloud))
    }

    public func readTextVersion(id: String, from history: WebDAVVersionHistory, in expected: WebDAVFolderPage)
        async throws -> TextDocumentValue {
        let (connection, resource, version) = try checkedVersion(id, from: history, in: expected)
        let bytes = try await run { try await connection.dav.readVersion(version, of: resource, on: connection.provider) }
        _ = try checkedVersion(id, from: history, in: expected)
        do { return try TextDocumentValue.original(bytes) }
        catch { throw WebDAVFailure.unsupportedText }
    }

    /// Seed a historical draft and bind its comparison/new-copy actions to
    /// the separately witnessed current original on the same checked page.
    public func readVersionForLocalDraft(id: String, from history: WebDAVVersionHistory, in expected: WebDAVFolderPage)
        async throws -> (contents: TextDocumentValue, original: WebDAVEditorDraft) {
        let (connection, resource, _) = try checkedVersion(id, from: history, in: expected)
        guard history.canCompare, resource.canReadOriginal(on: connection.provider), let page,
              let selected = page.items.first(where: { $0.id == history.itemID }), page.canDraftEarlierVersion(of: selected) else {
            throw WebDAVFailure.fileCopyUnavailable
        }
        let earlier = try await readTextVersion(id: id, from: history, in: expected)
        let current = try await readTextForDraft(selected, in: expected, allowsOriginalSave: false)
        _ = try checkedVersion(id, from: history, in: expected)
        guard let original = current.draft else { throw WebDAVFailure.changed }
        return (earlier, original)
    }

    public func compareTextVersion(id: String, from history: WebDAVVersionHistory, in expected: WebDAVFolderPage)
        async throws -> WebDAVVersionComparison {
        guard history.canCompare else { throw WebDAVFailure.unsupportedFile }
        let (connection, resource, version) = try checkedVersion(id, from: history, in: expected)
        let (saved, current) = try await run {
            try await connection.dav.compareVersion(version, to: resource, on: connection.provider, limit: Self.maximumTextBytes)
        }
        _ = try checkedVersion(id, from: history, in: expected)
        do { return .init(saved: try TextDocumentValue.original(saved), current: try TextDocumentValue.original(current)) }
        catch { throw WebDAVFailure.unsupportedText }
    }

    public func restoreEarlierNextcloudText(id: String, from versions: WebDAVVersionHistory, in expected: WebDAVFolderPage,
        history: WebDAVOriginalSaveHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> WebDAVOriginalSaveOutcome {
        let (connection, file, version) = try checkedVersion(id, from: versions, in: expected)
        let (_, displayed) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, permitsOriginalSave(on: .nextcloud), history.provider == .nextcloud,
              let item = displayed.items.first(where: { $0.id == versions.itemID }),
              displayed.canRestoreEarlierNextcloudText(of: item), let parent = displayed.observedFolder,
              versions.canRestoreText(version), let modified = file.modifiedAt, version.timestamp < modified else {
            throw WebDAVFailure.originalSaveUnavailable
        }
        guard await current() else { throw WebDAVFailure.changed }
        let result = try await run {
            try await connection.dav.compareVersion(version, to: file, on: .nextcloud, limit: Self.maximumTextBytes)
        }
        guard let saved = try? TextDocumentValue.original(result.0), (try? TextDocumentValue.original(result.1)) != nil else {
            throw WebDAVFailure.unsupportedText
        }
        guard await current() else { throw WebDAVFailure.changed }
        _ = try checkedVersion(id, from: versions, in: displayed)
        let opened = WebDAVEditorDraft(folder: displayed.folder, parent: parent, file: file, digest: WebDAVOriginalSaveIntent.digest(result.1))
        return try await saveOriginalDraft(saved, of: opened, in: displayed, history: history,
            earlierVersionID: version.id, confirming: current).outcome
    }

    public func prepareVersionDownload(id: String, from history: WebDAVVersionHistory, in expected: WebDAVFolderPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let maximum = history.stagedDownloadScope == nil ? Self.maximumDownloadBytes : Self.maximumStagedDownloadBytes
        let (connection, resource, version) = try checkedVersion(id, from: history, in: expected, upTo: maximum)
        guard history.canDownload(version, stagingAvailable: stateDirectory != nil) else { throw WebDAVFailure.unsupportedFile }
        let name = destination.lastPathComponent, parent = destination.deletingLastPathComponent()
        let (target, producer): (LocalFilePublicationDirectory, CloudDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) {
            let target = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalDownloadDestinations(target, names: [name])
            guard await current() else { throw FileOperationFailure.sourceChanged }
            if version.canDownload {
                let bytes = try await connection.dav.readVersion(version, of: resource, on: connection.provider, upTo: Self.maximumDownloadBytes)
                return (target, CloudDownloadProducer(body: bytes, access: access))
            }
            guard let scope = history.stagedDownloadScope, connection.stagedDownloadScope == scope,
                  let stateDirectory, let folder = expected.observedFolder, let count = version.byteCount else { throw WebDAVFailure.changed }
            let spool = try await ProviderTransferSpool.openWebDAVDownload(in: stateDirectory, expectedBytes: Int(count),
                provider: connection.provider, kind: .earlierVersion)
            do {
                let staged = try await connection.dav.receiveStagedVersion(version, of: resource, in: folder,
                    on: connection.provider, scope: scope, into: spool,
                    whileCurrent: current, receivedBytes: receivedBytes)
                return (target, CloudDownloadProducer(staged: staged, access: access))
            } catch {
                await spool.closeAndDrain()
                throw error
            }
        }
        return try await prepareCheckedDownload(producer, in: target, named: name, using: operations) {
            _ = try checkedVersion(id, from: history, in: expected, upTo: maximum)
            guard await current() else { throw FileOperationFailure.sourceChanged }
        }
    }

    public func copyEarlierVersionOnServer(id: String, from versions: WebDAVVersionHistory, named name: String,
        in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let limit = CloudUploadGroupReport.maximumFileBytes
        let (connection, original, version) = try checkedVersion(id, from: versions, in: expected, upTo: limit)
        let (_, displayed) = try checkedFolderPage(expected)
        guard !versions.isIncomplete, version.canCopyOnServer, let byteCount = version.byteCount,
              history.provider == connection.provider,
              let scope = displayed.earlierVersionCopyScope(itemID: versions.itemID), scope.provider == connection.provider,
              let parent = displayed.observedFolder, Self.acceptsUnusedSiblingName(name, differingFrom: original.name)
        else { throw WebDAVFailure.fileCopyUnavailable }
        let read: @Sendable () async throws -> Data = {
            guard await current() else { throw WebDAVFailure.changed }
            try await Self.checkCopyParent(parent, using: connection.dav)
            let bytes = try await connection.dav.readVersion(version, of: original, on: scope.provider, upTo: limit, unsharedExport: scope)
            try await Self.checkCopyParent(parent, using: connection.dav)
            guard await current() else { throw WebDAVFailure.changed }
            return bytes
        }
        if scope == .ownCloudServer {
            return try await run(deliveringSettlement: true) {
                try await Self.publishCheckedOwnCloudFile(named: name, byteCount: Int(byteCount), in: displayed,
                    on: connection.dav, history: history, confirming: current, distinctFrom: original,
                    reading: read, preparingSource: { try Task.checkCancellation() })
            }
        }
        return try await createFileCopy(named: name, in: displayed, history: history, confirming: current, distinctFrom: original,
            reading: read, confirmingSource: { bytes in
                guard try await read() == bytes else { throw WebDAVFailure.changed }
            })
    }

    func checkedVersion(_ id: String, from history: WebDAVVersionHistory, in expected: WebDAVFolderPage,
                                upTo limit: Int = WebDAVSession.maximumTextBytes) throws
        -> (Connection, WebDAVResource, WebDAVVersion) {
        try Task.checkCancellation()
        guard history.pageID == expected.id, let connection,
              connection.id == expected.folder.connectionID, expected.folder.isFiles,
              let page, page.id == expected.id, let selected = page.items.first(where: { $0.id == history.itemID }),
              page.canBrowseVersions(of: selected), let item = selected.resource,
              let version = history.versions.first(where: { $0.id == id && $0.canRead(upTo: limit) })
        else { throw WebDAVFailure.changed }
        return (connection, item, version)
    }

    public func checkStorage(in expected: WebDAVFolderPage) async throws -> WebDAVStorageStatus {
        guard let connection, connection.id == expected.folder.connectionID, connection.provider == expected.folder.provider,
              let page, page.id == expected.id, page.canCheckStorage, let folder = page.observedFolder
        else { throw WebDAVFailure.changed }
        return try await run {
            let observations = try await connection.dav.inspectStorage(page.folder.path)
            let matches = connection.provider.usesStandardDAV ? folder.matchesCollectionPath(observations) : folder.matchesFolder(observations)
            guard matches else { throw WebDAVFailure.changed }
            return .init(available: observations.quotaAvailable, usedBytes: observations.quotaUsed, provider: connection.provider)
        }
    }

    public func inspectFolderDownload(_ item: WebDAVItem, in expected: WebDAVFolderPage,
                                      allowingStaging: Bool = false) async throws -> WebDAVFolderDownload {
        let (connection, displayed) = try checkedFolderPage(expected)
        if let selected = displayed.trashFolderDownload(for: item) {
            let snapshot = try await run { try await connection.dav.captureNextcloudTrashFolder(selected) }
            _ = try checkedFolderPage(expected)
            return .init(pageID: displayed.id, itemID: item.id, contents: .trash(snapshot))
        }
        guard let source = displayed.downloadFolderResources(for: item),
              let scope = connection.folderReadScope else {
            throw WebDAVFailure.folderDownloadUnavailable
        }
        let supportsStaging = connection.canStageFolderRead(scope)
        let inventory: WebDAVFolderDownloadSnapshot
        do {
            inventory = try await run {
                try await connection.dav.captureFolderDownload(source.folder, in: source.parent, scope: scope,
                    allowingStaging: allowingStaging && supportsStaging)
            }
        } catch WebDAVFailure.folderDownloadSizeLimit where supportsStaging && !allowingStaging {
            throw WebDAVFailure.downloadStagingUnavailable
        }
        _ = try checkedFolderPage(expected)
        return .init(pageID: expected.id, itemID: item.id, contents: .live(inventory))
    }

    public func prepareFolderDownload(_ download: WebDAVFolderDownload, in expected: WebDAVFolderPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection? = nil,
        stagingIn stateDirectory: URL? = nil,
        progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedDirectoryPlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (connection, displayed) = try checkedFolderPage(expected)
        guard download.pageID == displayed.id, let item = displayed.items.first(where: { $0.id == download.itemID }) else {
            throw WebDAVFailure.changed
        }
        if case .trash(let snapshot) = download.contents {
            guard displayed.trashFolderDownload(for: item) == snapshot.selected else { throw WebDAVFailure.changed }
            let name = destination.lastPathComponent
            let (target, producer): (LocalFilePublicationDirectory, CloudFolderDownloadProducer) = try await run {
                let target = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(), chosenCloudRoots: chosenCloudRoots)
                try await operations.checkLocalFolderDownload(target, name: name,
                    longestPathBytes: snapshot.manifest.longestPathBytes, observing: directorySelection)
                func checkTree() async throws {
                    guard await current(),
                          try await connection.dav.captureNextcloudTrashFolder(snapshot.selected) == snapshot else {
                        throw WebDAVFailure.changed
                    }
                }
                try await checkTree()
                var contents: [CloudDownloadProducer] = []
                for (index, member) in snapshot.files.enumerated() {
                    let body = try await connection.dav.readNextcloudTrashTreeFile(member, in: snapshot.selected, confirming: current)
                    contents.append(.init(body: body, access: access))
                    await progress?(index + 1)
                }
                try await checkTree()
                return (target, .init(manifest: snapshot.manifest, contents: contents, access: access))
            }
            return try await prepareCheckedFolderDownload(producer, in: target, named: name, on: expected, using: operations, confirming: current)
        }
        guard case .live(let snapshot) = download.contents,
              let source = displayed.downloadFolderResources(for: item),
              let scope = connection.folderReadScope,
              snapshot.scope == scope else { throw WebDAVFailure.changed }
        let staging: URL?
        if download.requiresStaging {
            guard connection.canStageFolderRead(scope), let stateDirectory else {
                throw WebDAVFailure.downloadStagingUnavailable
            }
            staging = stateDirectory
        } else { staging = nil }
        let name = destination.lastPathComponent
        let (target, producer): (LocalFilePublicationDirectory, CloudFolderDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) {
            let parent = destination.deletingLastPathComponent()
            let target = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalFolderDownload(target, name: name,
                longestPathBytes: snapshot.manifest.longestPathBytes, observing: directorySelection)
            guard await current() else { throw FileOperationFailure.sourceChanged }
            func checkInventory() async throws {
                let fresh = try await connection.dav.captureFolderDownload(source.folder, in: source.parent, scope: scope,
                    allowingStaging: staging != nil)
                guard snapshot.matches(fresh) else { throw WebDAVFailure.changed }
            }
            try await checkInventory()
            var contents: [CloudDownloadProducer] = []
            do {
                var completed = 0
                let total = Int(download.logicalBytes)
                for (index, item) in snapshot.files.enumerated() {
                    guard await current(), let length = item.byteCount,
                          let parent = snapshot.collections.first(where: { item.path.dropLast().elementsEqual($0.path) })
                    else { throw FileOperationFailure.sourceChanged }
                    let member: CloudDownloadProducer
                    if let staging, length > 0 {
                        let spool = try await ProviderTransferSpool.openWebDAVDownload(in: staging, expectedBytes: Int(length),
                            provider: connection.provider, kind: .folderMember)
                        do {
                            let before = completed
                            let report: @Sendable (Int, Int) async -> Void = { count, _ in await receivedBytes?(before + count, total) }
                            if let unshared = scope.unshared {
                                try await connection.dav.receiveCheckedFile(item, in: parent, into: spool, scope: unshared,
                                    whileCurrent: current, receivedBytes: report, folderMember: true)
                            } else {
                                try await connection.dav.receiveStandardFile(item, in: parent, into: spool, whileCurrent: current,
                                    receivedBytes: report, folderMember: true)
                            }
                            let body = try await spool.seal(expectedSHA256: nil)
                            member = CloudDownloadProducer(staged: body, access: access)
                        } catch {
                            await spool.closeAndDrain()
                            throw error
                        }
                    } else {
                        let body = if let unshared = scope.unshared {
                            try await connection.dav.readFile(item, upTo: CloudDownloadProducer.maximumBufferedBytes,
                                unsharedExport: unshared, projectParent: parent, confirming: current)
                        } else {
                            try await connection.dav.readStandardFolderFile(item, in: parent, whileCurrent: current)
                        }
                        member = CloudDownloadProducer(body: body, access: access)
                    }
                    contents.append(member)
                    completed += Int(length)
                    await progress?(index + 1)
                }
                try await checkInventory()
                return (target, .init(manifest: snapshot.manifest, contents: contents, access: access))
            } catch {
                for member in contents { await member.closeAndDrain() }
                throw error
            }
        }
        return try await prepareCheckedFolderDownload(producer, in: target, named: name, on: expected, using: operations, confirming: current)
    }

    func prepareCheckedFolderDownload(_ producer: CloudFolderDownloadProducer, in target: LocalFilePublicationDirectory,
        named name: String, on expected: WebDAVFolderPage, using operations: RecoverableFileOperations,
        confirming current: @MainActor @Sendable () -> Bool) async throws -> ReceivedDirectoryPlan {
        let plan: ReceivedDirectoryPlan
        do {
            _ = try checkedFolderPage(expected)
            plan = try await operations.prepareLocalFolderDownload(target, name: name) { check in
                try check()
                return producer
            }
        } catch {
            await producer.closeAndDrain()
            throw error
        }
        do {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            _ = try checkedFolderPage(expected)
            return plan
        } catch {
            await operations.discardUnusedReceivedDirectory(plan)
            throw error
        }
    }

    public func prepareDownload(_ item: WebDAVItem, in expected: WebDAVFolderPage,
                                to destination: URL, using operations: RecoverableFileOperations,
                                chosenCloudRoots: [URL], retaining access: any Sendable,
                                observing directorySelection: FileOperationSelection? = nil,
                                stagingIn stateDirectory: URL? = nil,
                                receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (connection, listed, resource) = try checkedItem(item, in: expected)
        guard listed.canDownload else { throw WebDAVFailure.unsupportedFile }
        let name = destination.lastPathComponent
        let parent = destination.deletingLastPathComponent()
        let (directory, producer): (LocalFilePublicationDirectory, CloudDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) {
            let target = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalDownloadDestinations(target, names: [name], observing: directorySelection)
            try await connection.checkSearchScope(expected.folder)
            guard await current() else { throw FileOperationFailure.sourceChanged }
            if listed.requiresDownloadStaging {
                guard let stateDirectory else { throw WebDAVFailure.downloadStagingUnavailable }
                guard expected.folder.isFiles, !expected.isIncomplete, let folder = expected.observedFolder,
                      let length = resource.byteCount else { throw WebDAVFailure.changed }
                let scope = connection.fileDownloadScope
                guard scope != nil || connection.provider.usesStandardDAV else { throw WebDAVFailure.changed }
                let spool = try await ProviderTransferSpool.openWebDAVDownload(in: stateDirectory, expectedBytes: Int(length),
                    provider: connection.provider, kind: .selectedFile)
                do {
                    if let scope {
                        try await connection.dav.receiveCheckedFile(resource, in: folder, into: spool,
                            scope: scope, whileCurrent: current, receivedBytes: receivedBytes)
                    } else {
                        try await connection.dav.receiveStandardFile(resource, in: folder, into: spool,
                            whileCurrent: current, receivedBytes: receivedBytes)
                    }
                    let body = try await spool.seal(expectedSHA256: nil)
                    return (target, CloudDownloadProducer(staged: body, access: access))
                } catch {
                    await spool.closeAndDrain()
                    throw error
                }
            }
            let body: Data
            if connection.project != nil {
                guard let scope = connection.fileDownloadScope, let folder = expected.observedFolder else { throw WebDAVFailure.changed }
                body = try await connection.dav.readFile(resource, upTo: Self.maximumDownloadBytes,
                    unsharedExport: scope, projectParent: folder, confirming: current)
            } else {
                body = try await connection.dav.readFile(resource, upTo: Self.maximumDownloadBytes,
                    requiringFavorite: expected.folder.isFavorites)
            }
            try await connection.checkSearchScope(expected.folder)
            return (target, CloudDownloadProducer(body: body, access: access))
        }
        return try await prepareCheckedDownload(producer, in: directory, named: name, using: operations) {
            _ = try checkedItem(item, in: expected)
            guard await current() else { throw FileOperationFailure.sourceChanged }
        }
    }

    public func prepareTrashCopy(_ item: WebDAVItem, in expected: WebDAVFolderPage, to destination: URL,
                                 using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
                                 stagingIn stateDirectory: URL? = nil,
                                 receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                 confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (connection, selected) = try checkedTrashFile(item, in: expected, allowingStaging: true)
        let name = destination.lastPathComponent, parent = destination.deletingLastPathComponent()
        let (directory, producer): (LocalFilePublicationDirectory, CloudDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) {
            let target = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalDownloadDestinations(target, names: [name], observing: nil)
            guard await current() else { throw FileOperationFailure.sourceChanged }
            if selected.canDownloadCopy {
                return (target, CloudDownloadProducer(body: try await connection.dav.readTrashCopy(selected, confirming: current),
                    access: access))
            }
            guard let stateDirectory, let count = selected.byteCount.flatMap(Int.init(exactly:)) else {
                throw WebDAVFailure.downloadStagingUnavailable
            }
            let spool = try await ProviderTransferSpool.openWebDAVDownload(in: stateDirectory, expectedBytes: count,
                provider: .nextcloud, kind: .trashFile)
            do {
                let staged = try await connection.dav.receiveStagedTrashCopy(selected, into: spool,
                    whileCurrent: current, receivedBytes: receivedBytes)
                return (target, CloudDownloadProducer(staged: staged, access: access))
            } catch {
                await spool.closeAndDrain()
                throw error
            }
        }
        return try await prepareCheckedDownload(producer, in: directory, named: name, using: operations) {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            _ = try checkedTrashFile(item, in: expected, allowingStaging: true)
        }
    }

    public func nextcloudTrashCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage,
                                         to destination: WebDAVFolderPage) throws -> NextcloudTrashCopySource {
        _ = try checkedTrashFile(item, in: expected)
        guard expected.canCopyTrashToNextcloudFolder(item, destination: destination)
        else { throw WebDAVFailure.fileCopyUnavailable }
        return .init(session: self, page: expected, item: item)
    }

    func readConnectedTrashCopy(_ source: NextcloudTrashCopySource,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        let (connection, selected) = try checkedTrashFile(source.item, in: source.page)
        let bytes = try await run { try await connection.dav.readTrashCopy(selected, confirming: current) }
        _ = try checkedTrashFile(source.item, in: source.page)
        return bytes
    }

    public func observeTrashFormerFolder(_ item: WebDAVItem, in expected: WebDAVFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> NextcloudTrashFormerFolder {
        let (connection, entry) = try checkedTrashFile(item, in: expected)
        guard expected.canCopyTrashToFormerFolder(item), let path = entry.formerParent else {
            throw WebDAVFailure.fileCopyUnavailable
        }
        let client = connection.dav
        let location = try await run {
            guard await current() else { throw WebDAVFailure.changed }
            try await client.checkNextcloudTrashItem(entry)
            let ancestors = try await client.folderCreationAncestors(of: path)
            let listing = try await client.list(path)
            let folder = connection.page(for: listing)
            guard folder.canCreateFileCopy, listing.subject.path == path else { throw WebDAVFailure.fileCopyUnavailable }
            try await client.recheckFolderCreationAncestors(ancestors)
            try await Self.checkFileCopyParent(listing.subject, client: client)
            try await client.checkNextcloudTrashItem(entry)
            guard await current() else { throw WebDAVFailure.changed }
            return NextcloudTrashFormerFolder(pageID: expected.id, entry: entry, folder: folder, ancestors: ancestors)
        }
        _ = try checkedTrashFile(item, in: expected)
        return location
    }

    public func copyTrashFile(_ item: WebDAVItem, to location: NextcloudTrashFormerFolder, named name: String,
        in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let (connection, entry) = try checkedTrashFile(item, in: expected)
        guard expected.canCopyTrashToFormerFolder(item), location.pageID == expected.id, location.entry == entry,
              location.folder.folder.connectionID == connection.id, let parent = location.folder.observedFolder,
              entry.formerParent == parent.path else { throw WebDAVFailure.changed }
        let client = connection.dav
        return try await run(deliveringSettlement: true) {
            try await client.recheckFolderCreationAncestors(location.ancestors)
            try await Self.checkFileCopyParent(parent, client: client)
            return try await Self.publishCheckedFileCopy(named: name, in: location.folder, client: client, history: history,
                confirming: current, reading: { try await client.readTrashCopy(entry, confirming: current) }, confirmingSource: { bytes in
                    guard try await client.readTrashCopy(entry, confirming: current) == bytes else { throw WebDAVFailure.changed }
                    try await client.recheckFolderCreationAncestors(location.ancestors)
                    try await Self.checkFileCopyParent(parent, client: client)
                })
        }
    }

    func prepareCheckedDownload(_ producer: CloudDownloadProducer, in directory: LocalFilePublicationDirectory, named name: String,
        using operations: RecoverableFileOperations, validate: () async throws -> Void) async throws -> ReceivedFilePlan {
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

    public func createFolder(named name: String, in expected: WebDAVFolderPage, history: WebDAVFolderHistory,
                             confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> WebDAVFolderCreationOutcome {
        let (connection, displayed) = try checkedFolderPage(expected)
        if connection.provider == .standard {
            guard displayed.canCreateFolder, let root = displayed.standardRootFolder else {
                throw WebDAVFailure.folderCreationUnavailable
            }
            guard WebDAVFolderIntent.validName(name) else { throw FileOperationFailure.invalidRequest }
            guard !displayed.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, name) }) else {
                throw WebDAVFailure.nameInUse
            }
            let intent = StandardWebDAVRootIntent(root: root, name: name)
            return try await run(deliveringSettlement: true) {
                try await Self.publishStandardRootFolder(intent, on: connection.dav, history: history, confirming: current)
            }
        }
        let request = try Self.folderCreationIntent(named: name, in: displayed, on: connection)
        let personalFolder: WebDAVUnsharedExport?
        if displayed.allowsPersonalFolderCreation {
            guard let scope = displayed.personalFolderScope, let parent = displayed.observedFolder,
                  scope.admitsFolder(parent), connection.dav.credential.appCredential != nil else {
                throw WebDAVFailure.folderCreationUnavailable
            }
            personalFolder = scope
        } else { personalFolder = nil }
        return try await run(deliveringSettlement: true) {
            try await Self.publishCheckedFolder(request, on: connection.dav, history: history, confirming: current,
                personalFolder: personalFolder).outcome
        }
    }

    static func publishStandardRootFolder(_ intent: StandardWebDAVRootIntent, on client: WebDAVClient,
        history: WebDAVFolderHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> WebDAVFolderCreationOutcome {
        guard let leaf = WebDAVServer.wireSegment(intent.name) else { throw FileOperationFailure.invalidRequest }
        let receipt = try await history.addStandardRoot(intent)
        var submitted = false
        do {
            let occupant = try await client.inspectIfPresent([leaf])
            guard let before = try await client.standardRootFolderWitness(), intent.matchesRoot(before), before.canBind,
                  await current() else { throw WebDAVFailure.changed }
            guard occupant == nil else { throw WebDAVFailure.nameInUse }
            try Task.checkCancellation()
            submitted = true
            let response = try await client.createStandardRootFolder(named: intent.name, at: before)
            if response.status == 405 || response.status == 412 {
                guard try await client.inspectIfPresent([leaf]) != nil,
                      let after = try await client.standardRootFolderWitness(), intent.matchesRoot(after)
                else { return .needsReview }
                return await retireStandardRootFolderRecord(receipt, in: history) ? .nameInUse : .refusedWithLocalRecord
            }
            guard response.status == 201 else { return .needsReview }
            let listing = try await client.list([leaf])
            guard listing.subject.path == [leaf], listing.children.isEmpty, !listing.isIncomplete,
                  let after = try await client.standardRootFolderWitness(), intent.matchesRoot(after) else { return .needsReview }
            try Task.checkCancellation()
            // The server acknowledged creation and the name is visible. The
            // acknowledgement contains no child identity for a later write.
            return .acceptedByServer(localRecordRetained: !(await retireStandardRootFolderRecord(receipt, in: history)))
        } catch {
            if submitted { return .needsReview }
            guard await retireStandardRootFolderRecord(receipt, in: history) else { return .refusedWithLocalRecord }
            throw error
        }
    }

    static func retireStandardRootFolderRecord(_ receipt: WebDAVFolderHistory.StandardRootReservation,
        in history: WebDAVFolderHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retireStandardRoot(receipt); return true }
            catch { return false }
        }.value
    }

    static func folderCreationIntent(named name: String, in displayed: WebDAVFolderPage, on connection: Connection)
        throws -> WebDAVFolderIntent {
        guard displayed.canCreateFolder, let folder = displayed.observedFolder, let parentID = folder.fileID else {
            throw WebDAVFailure.folderCreationUnavailable
        }
        guard WebDAVFolderIntent.validName(name), WebDAVServer.wireSegment(name) != nil else {
            throw FileOperationFailure.invalidRequest
        }
        guard !displayed.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, name) }) else {
            throw WebDAVFailure.nameInUse
        }
        return .init(account: try WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider),
            parentID: parentID, parentInstanceID: folder.instanceFileID, parentPath: folder.path, name: name)
    }

    /// Return a destination witness only when one creation and its empty listing agree.
    static func publishCheckedFolder(_ intent: WebDAVFolderIntent, on client: WebDAVClient,
        history: WebDAVFolderHistory, confirming current: @MainActor @Sendable () -> Bool,
        personalFolder: WebDAVUnsharedExport? = nil, acceptingCreated: @Sendable (WebDAVResource) -> Bool = { _ in true },
        revalidating scope: @Sendable () async throws -> Void = {}) async throws
        -> (outcome: WebDAVFolderCreationOutcome, listing: WebDAVListing?) {
        let parentPath = intent.route
        guard let child = WebDAVServer.wireSegment(intent.name) else { throw FileOperationFailure.invalidRequest }
        let destination = parentPath + [child]
        func matchesParent(_ parent: WebDAVResource) -> Bool {
            intent.matchesParent(parent) && (personalFolder?.admitsFolder(parent) ?? true)
        }
        func checkNestedPersonalBinding() async throws {
            if !parentPath.isEmpty, let personalFolder {
                try await client.checkAppTokenPersonalSpace(personalFolder)
            }
        }
        let receipt = try await history.add(intent)
        var submitted = false
        do {
            try await checkNestedPersonalBinding()
            let ancestors = try await client.folderCreationAncestors(of: parentPath)
            guard !ancestors.contains(where: { $0.instanceFileID == intent.parentInstanceID }),
                  personalFolder.map({ personal in ancestors.allSatisfy(personal.admitsFolder) }) != false
            else { throw WebDAVFailure.changed }
            let parent = try await client.inspect(parentPath, collection: true)
            guard matchesParent(parent), parent.canCreateChildFolder else { throw WebDAVFailure.changed }
            guard try await client.inspectIfPresent(destination) == nil else { throw WebDAVFailure.nameInUse }
            try await client.recheckFolderCreationAncestors(ancestors, in: personalFolder)
            let confirmed = try await client.inspect(parentPath, collection: true)
            guard matchesParent(confirmed), confirmed.canCreateChildFolder else { throw WebDAVFailure.changed }
            try await scope()
            guard await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            submitted = true
            let response = try await client.createEmptyFolder(destination)
            if response.status == 405 || response.status == 412 {
                guard try await client.inspectIfPresent(destination) != nil else { return (.needsReview, nil) }
                try await checkNestedPersonalBinding()
                try await client.recheckFolderCreationAncestors(ancestors, in: personalFolder)
                guard try matchesParent(await client.inspect(parentPath, collection: true)) else { return (.needsReview, nil) }
                return await Self.retireFolderRecord(receipt, in: history) ? (.nameInUse, nil) : (.refusedWithLocalRecord, nil)
            }
            guard response.status == 201 else { return (.needsReview, nil) }
            if let personalFolder {
                // Personal-space servers can acknowledge creation without an object ID.
                // Confirm the visible name without granting a follow-on writer.
                let report = try await client.list(destination)
                guard report.subject.path == destination, personalFolder.admitsFolder(report.subject),
                      report.subject.instanceFileID != intent.parentInstanceID,
                      !ancestors.contains(where: { $0.instanceFileID == report.subject.instanceFileID }),
                      response.createdFileID.map({ $0 == report.subject.instanceFileID }) ?? true,
                      report.children.isEmpty, !report.isIncomplete else { return (.needsReview, nil) }
                try await checkNestedPersonalBinding()
                try await client.recheckFolderCreationAncestors(ancestors, in: personalFolder)
                guard try matchesParent(await client.inspect(parentPath, collection: true)) else { return (.needsReview, nil) }
                try Task.checkCancellation()
                let retired = await Self.retireFolderRecord(receipt, in: history)
                return (.acceptedByServer(localRecordRetained: !retired), nil)
            }
            guard let produced = response.createdFileID, WebDAVResource.validFileID(produced) else { return (.needsReview, nil) }
            let result = try await client.list(destination)
            guard result.subject.instanceFileID == produced, let childID = result.subject.fileID,
                  childID != intent.parentID, result.children.isEmpty, !result.isIncomplete,
                  acceptingCreated(result.subject) else { return (.needsReview, nil) }
            try await client.recheckFolderCreationAncestors(ancestors)
            guard try matchesParent(await client.inspect(parentPath, collection: true)) else { return (.needsReview, nil) }
            let verified = await Self.retireFolderRecord(receipt, in: history)
            return (verified ? .created : .createdWithLocalRecord, result)
        } catch {
            if submitted { return (.needsReview, nil) }
            guard await Self.retireFolderRecord(receipt, in: history) else { return (.refusedWithLocalRecord, nil) }
            throw error
        }
    }

    public func pendingFolderReviews(in expected: WebDAVFolderPage, history: WebDAVFolderHistory) async throws -> [WebDAVFolderReview] {
        let (connection, displayed) = try checkedFolderPage(expected)
        if let account = displayed.standardRootAccount {
            let activity = try await history.pendingStandardRoots(account: account)
            _ = try checkedFolderPage(expected)
            return activity
        }
        guard displayed.allowsFolderChanges, displayed.folder.isFiles else {
            throw WebDAVFailure.changed
        }
        let account = try WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider)
        let activity = try await history.pending(account: account)
        _ = try checkedFolderPage(expected)
        return activity.filter {
            guard case .folder(let intent) = $0.record else { return false }
            return intent.route.starts(with: displayed.folder.path)
        }
    }

    public func verifyFolderReview(_ review: WebDAVFolderReview, in expected: WebDAVFolderPage,
                                   history: WebDAVFolderHistory) async throws -> WebDAVFolderReviewState {
        let (connection, displayed) = try checkedFolderPage(expected)
        if case .standardRoot(let intent) = review.record {
            guard displayed.standardRootAccount == intent.account,
                  let leaf = WebDAVServer.wireSegment(intent.name) else { throw WebDAVFailure.changed }
            let client = connection.dav
            let result: WebDAVFolderReviewState = try await run {
                let receipt = try await history.reserveStandardRoot(intent)
                defer { withExtendedLifetime(receipt) {} }
                guard let before = try await client.standardRootFolderWitness(), intent.matchesRoot(before) else {
                    return .parentNotOpen
                }
                let observed = try await client.inspectIfPresent([leaf])
                guard let after = try await client.standardRootFolderWitness(), intent.matchesRoot(after) else {
                    return .parentNotOpen
                }
                guard let observed else { return .nameVacant }
                return observed.isFolder ? .folderVisible : .fileVisible
            }
            _ = try checkedFolderPage(expected)
            return result
        }
        guard displayed.allowsFolderChanges, displayed.folder.isFiles,
              let folder = displayed.observedFolder, case .folder(let intent) = review.record else { throw WebDAVFailure.changed }
        let client = connection.dav
        guard try WebDAVFolderIntent.accountBinding(client, provider: connection.provider) == intent.account else {
            throw WebDAVFailure.changed
        }
        let checksPersonalDescendant = !intent.route.isEmpty && connection.provider.usesPersonalSpace
            && !displayed.isProjectSpace
        let isRecordedParent = intent.route == folder.path
        guard isRecordedParent || (displayed.folder.isRoot && checksPersonalDescendant) else { return .parentNotOpen }
        guard !isRecordedParent || intent.matchesParent(folder) else { throw WebDAVFailure.changed }
        guard let child = WebDAVServer.wireSegment(intent.name) else {
            throw WebDAVFailure.changed
        }
        let destination = intent.route + [child]
        let result: WebDAVFolderReviewState = try await run {
            let receipt = try await history.reserve(review)
            defer { withExtendedLifetime(receipt) {} }
            if checksPersonalDescendant {
                // The private account key predates spaces. Check the recorded
                // parent ID's space before using its path on this connection.
                guard let scope = displayed.personalFolderScope, case .space(let provider, let spaceID, _) = scope,
                      provider == connection.provider, scope.admitsFolder(folder),
                      intent.parentID == intent.parentInstanceID,
                      WebDAVResource.fileID(intent.parentID, belongsToSpace: spaceID) else { throw WebDAVFailure.changed }
                func checkTrail() async throws -> [WebDAVResource] {
                    do {
                        return try await client.checkedFolderTrail(at: intent.route, scope: .unshared(scope)) { intent.matchesParent($0) }
                    } catch WebDAVFailure.folderDownloadUnavailable { throw WebDAVFailure.changed }
                }
                try await client.checkAppTokenPersonalSpace(scope)
                let trail = try await checkTrail()
                let observed = try await client.inspectIfPresent(destination)
                if let observed {
                    guard (observed.isFolder ? scope.admitsFolder(observed) : scope.admitsFile(observed)),
                          !trail.contains(where: { $0.fileID == observed.fileID }) else { throw WebDAVFailure.changed }
                }
                try await client.checkAppTokenPersonalSpace(scope)
                let current = try await checkTrail()
                guard current.elementsEqual(trail, by: { $0.matchesFolder($1) }) else { throw WebDAVFailure.changed }
                guard let observed else { return .nameVacant }
                return observed.isFolder ? .folderVisible : .fileVisible
            }
            guard try intent.matchesParent(await client.inspect(intent.route, collection: true)) else { throw WebDAVFailure.changed }
            let observed = try await client.inspectIfPresent(destination)
            guard try intent.matchesParent(await client.inspect(intent.route, collection: true)) else { throw WebDAVFailure.changed }
            guard let observed else { return .nameVacant }
            return observed.isFolder ? .folderVisible : .fileVisible
        }
        _ = try checkedFolderPage(expected)
        return result
    }

    public func forgetFolderReview(_ review: WebDAVFolderReview, in expected: WebDAVFolderPage, history: WebDAVFolderHistory)
        async throws {
        let (connection, displayed) = try checkedFolderPage(expected)
        if case .standardRoot(let intent) = review.record {
            guard displayed.standardRootAccount == intent.account else { throw WebDAVFailure.changed }
            try await run {
                let reservation = try await history.reserveStandardRoot(intent)
                try await history.retireStandardRoot(reservation)
            }
            return
        }
        guard displayed.allowsFolderChanges, displayed.folder.isFiles,
              case .folder(let intent) = review.record,
              try WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider) == intent.account,
              intent.route.starts(with: displayed.folder.path) else {
            throw WebDAVFailure.changed
        }
        try await run {
            let reservation = try await history.reserve(review)
            try await history.retire(reservation)
        }
    }

}
