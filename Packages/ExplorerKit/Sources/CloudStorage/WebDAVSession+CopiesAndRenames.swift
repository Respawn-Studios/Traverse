import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
import ExplorerCore
import FileOperations
import Foundation


@_spi(ApplicationOwnership)
extension WebDAVSession {
    public static func acceptsFileCopyName(_ name: String) -> Bool { WebDAVFolderIntent.validName(name) }

    public static func acceptsUnusedSiblingName(_ name: String, differingFrom original: String) -> Bool {
        acceptsFileCopyName(name) && !WebDAVFolderIntent.matchesName(name, original)
    }

    public func publishDraftCopy(_ contents: TextDocumentValue, named name: String, of draft: WebDAVEditorDraft,
                                 in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory,
                                 confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let (connection, displayed) = try checkedFolderPage(expected)
        let bytes = contents.encoded
        guard displayed.canCreateFileCopy || displayed.canUploadOwnCloudFile || displayed.canCreateStandardRootFile
        else { throw WebDAVFailure.fileCopyUnavailable }
        guard draft.showsOriginal(in: displayed) else { throw WebDAVFailure.changed }
        guard bytes.count <= Self.maximumTextBytes, Self.acceptsUnusedSiblingName(name, differingFrom: draft.name) else {
            throw FileOperationFailure.invalidRequest
        }
        if connection.provider == .standard {
            return try await createStandardRootFile(named: name, in: displayed, history: history, confirming: current,
                reading: { bytes }, confirmingSource: { _ in
                    _ = try await draft.readOriginal(using: connection.dav)
                })
        }
        if connection.provider == .ownCloudServer {
            return try await run(deliveringSettlement: true) {
                try await Self.publishCheckedOwnCloudFile(named: name, byteCount: bytes.count, in: displayed,
                    on: connection.dav, history: history, confirming: current, distinctFrom: draft.file,
                    reading: {
                        _ = try await draft.readOriginal(using: connection.dav)
                        return bytes
                    }, preparingSource: { try Task.checkCancellation() })
            }
        }
        return try await createFileCopy(named: name, in: displayed, history: history, confirming: current,
            reading: { bytes }, confirmingSource: { _ in
                _ = try await draft.readOriginal(using: connection.dav)
            })
    }

    public func saveOriginalDraft(_ contents: TextDocumentValue, of draft: WebDAVEditorDraft,
        in expected: WebDAVFolderPage, history: WebDAVOriginalSaveHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVOriginalSaveResult {
        try await saveOriginalDraft(contents, of: draft, in: expected, history: history, earlierVersionID: nil, confirming: current)
    }

    func saveOriginalDraft(_ contents: TextDocumentValue, of draft: WebDAVEditorDraft,
        in expected: WebDAVFolderPage, history: WebDAVOriginalSaveHistory, earlierVersionID: String?,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVOriginalSaveResult {
        let (connection, page) = try checkedFolderPage(expected)
        let bytes = contents.encoded, provider = connection.provider
        guard permitsOriginalSave(on: provider), history.provider == provider,
              draft.canReviewOriginalSave(in: page), bytes.count <= Self.maximumTextBytes,
              let parentID = draft.parent.fileID, let parentInstance = draft.parent.instanceFileID,
              let fileID = draft.file.fileID, let fileInstance = draft.file.instanceFileID,
              let tag = draft.file.etag, tag.isStrong else { throw WebDAVFailure.originalSaveUnavailable }
        let digest = WebDAVOriginalSaveIntent.digest(bytes)
        guard digest != draft.digest else { return .init(outcome: .noChanges, continuingDraft: nil) }
        let client = connection.dav
        let intent = WebDAVOriginalSaveIntent(version: earlierVersionID == nil ? 1 : 2, id: UUID(),
            account: try WebDAVFolderIntent.accountBinding(client, provider: provider), folder: draft.parent.path,
            parentID: parentID, parentInstanceID: parentInstance, fileID: fileID, fileInstanceID: fileInstance, name: draft.name,
            openedValidator: WebDAVOriginalSaveIntent.digest(Data(tag.value.utf8)), openedDigest: draft.digest,
            submittedDigest: digest, earlierVersionID: earlierVersionID)
        return try await run(deliveringSettlement: true) {
            let result = if provider == .openCloud {
                try await OpenCloudOriginalSave(client: client, intent: intent).perform(opened: draft.file, edited: bytes,
                    history: history, confirming: current)
            } else {
                try await WebDAVOriginalSave(client: client, intent: intent, provider: provider).perform(opened: draft.file, edited: bytes,
                    history: history, confirming: current)
            }
            let next = result.unlockedFile.flatMap { file -> WebDAVEditorDraft? in
                guard file.canUpdateOriginal(on: provider), let freshTag = file.etag, freshTag.isStrong, freshTag != tag else { return nil }
                return .init(folder: draft.folder, parent: draft.parent, file: file, digest: digest)
            }
            return .init(outcome: result.outcome, continuingDraft: next)
        }
    }

    public func pendingOriginalSaves(in expected: WebDAVFolderPage, history: WebDAVOriginalSaveHistory) async throws
        -> [WebDAVOriginalSaveReview] {
        let (connection, page) = try checkedFolderPage(expected)
        let provider = connection.provider
        guard permitsOriginalSave(on: provider), history.provider == provider, page.allowsOriginalSaveActivity else {
            throw WebDAVFailure.originalSaveUnavailable
        }
        let reviews = try await history.pending(account: WebDAVFolderIntent.accountBinding(connection.dav, provider: provider))
        _ = try checkedFolderPage(expected)
        return page.folder.isRoot ? reviews : reviews.filter { $0.intent.folder == page.folder.path }
    }

    public func checkOriginalSave(_ review: WebDAVOriginalSaveReview, in expected: WebDAVFolderPage,
        history: WebDAVOriginalSaveHistory) async throws -> WebDAVOriginalSaveState {
        let (connection, page) = try checkedOriginalSaveReview(review, in: expected, history: history)
        let intent = review.intent
        guard page.folder.path == intent.folder, page.observedFolder.map(intent.matchesParent) == true else { return .parentNotOpen }
        let state = try await run {
            let record = try await history.reserve(review)
            defer { withExtendedLifetime(record) {} }
            if connection.provider == .openCloud {
                return try await OpenCloudOriginalSave(client: connection.dav, intent: intent).checkCurrent()
            }
            return try await WebDAVOriginalSave(client: connection.dav, intent: intent, provider: connection.provider).checkCurrent()
        }
        _ = try checkedFolderPage(expected)
        return state
    }

    public func clearOriginalSave(_ review: WebDAVOriginalSaveReview, in expected: WebDAVFolderPage,
        history: WebDAVOriginalSaveHistory) async throws {
        _ = try checkedOriginalSaveReview(review, in: expected, history: history)
        let record = try await history.reserve(review)
        _ = try checkedOriginalSaveReview(review, in: expected, history: history)
        try await history.retire(record)
    }

    func permitsOriginalSave(on provider: WebDAVProvider) -> Bool {
        guard originalSaveProvider == provider else { return false }
        return switch provider {
        case .nextcloud: true
        case .ownCloudServer, .openCloud: serverChanges == .qualifiedWrites
        default: false
        }
    }

    func checkedOriginalSaveReview(_ review: WebDAVOriginalSaveReview, in expected: WebDAVFolderPage,
                                           history: WebDAVOriginalSaveHistory) throws
        -> (Connection, WebDAVFolderPage) {
        let (connection, page) = try checkedFolderPage(expected)
        let provider = connection.provider
        guard permitsOriginalSave(on: provider), history.provider == provider, page.allowsOriginalSaveActivity,
              page.folder.isRoot || review.intent.folder == page.folder.path,
              try WebDAVFolderIntent.accountBinding(connection.dav, provider: provider) == review.intent.account else {
            throw WebDAVFailure.changed
        }
        return (connection, page)
    }

    public func uploadFileCopy(_ source: NextcloudUploadSource, named name: String, in expected: WebDAVFolderPage,
                               excluding roots: [URL], history: WebDAVFileCopyHistory,
                               stagingIn stateDirectory: URL? = nil,
                               reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in },
                               confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> WebDAVFileCopyOutcome {
        if expected.folder.provider == .standard {
            guard source.byteCount <= Self.maximumStandardRootUploadBytes else { throw WebDAVFailure.responseLimit }
            return try await createStandardRootFile(named: name, in: expected, history: history, confirming: current,
                reading: { try await source.read(excluding: roots) }, confirmingSource: { contents in
                    guard try await source.read(excluding: roots) == contents else { throw WebDAVFailure.changed }
                })
        }
        let classic = expected.folder.provider == .ownCloudServer
        if classic {
            guard expected.canUploadOwnCloudFile else { throw WebDAVFailure.fileCopyUnavailable }
            guard source.byteCount > 0 else { throw WebDAVFailure.responseLimit }
            if source.byteCount <= Self.maximumOwnCloudUploadBytes {
                return try await createOwnCloudFileCopy(source, named: name, in: expected, excluding: roots,
                    history: history, confirming: current, reporting: progress)
            }
        }
        if classic || source.byteCount > NextcloudUploadSource.maximumBytes {
            guard let stateDirectory else { throw WebDAVFailure.uploadStagingUnavailable }
            return try await stageAndPublishFileCopy(named: name, in: expected, byteCount: source.byteCount, history: history,
                stagingIn: stateDirectory, confirming: current, reporting: progress) { spool in
                    try await source.stage(excluding: roots, into: spool)
                } confirmingSource: {
                    try await source.validate(excluding: roots)
                }
        }
        return try await createFileCopy(named: name, in: expected, history: history, confirming: current,
            reading: { try await source.read(excluding: roots) }, confirmingSource: { bytes in
                guard try await source.read(excluding: roots) == bytes else { throw WebDAVFailure.changed }
            })
    }

    func createOwnCloudFileCopy(_ source: NextcloudUploadSource?, named name: String, in expected: WebDAVFolderPage,
        excluding roots: [URL], history: WebDAVFileCopyHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> WebDAVFileCopyOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        return try await run(deliveringSettlement: true) {
            try await Self.publishCheckedOwnCloudFile(named: name, byteCount: source?.byteCount ?? 0, in: page,
                on: connection.dav, history: history, confirming: current, reporting: progress,
                reading: { try await source?.read(excluding: roots) ?? Data() },
                preparingSource: { if let source { try await source.validate(excluding: roots) } })
        }
    }

    static func publishCheckedOwnCloudFile(named name: String, byteCount: Int, in page: WebDAVFolderPage,
        on client: WebDAVClient, history: WebDAVFileCopyHistory, confirming current: @MainActor @Sendable () -> Bool,
        distinctFrom original: WebDAVResource? = nil,
        reporting progress: @MainActor @Sendable (Int, Int) -> Void = { _, _ in },
        reading read: @Sendable () async throws -> Data, preparingSource: @Sendable () async throws -> Void,
        recheckingScope: @Sendable () async throws -> Void = {}) async throws -> WebDAVFileCopyOutcome {
        guard history.provider == .ownCloudServer, page.canUploadOwnCloudFile,
              let parent = page.observedFolder, let parentID = parent.fileID, let parentInstanceID = parent.instanceFileID
        else { throw WebDAVFailure.fileCopyUnavailable }
        let route = WebDAVChunkedUpload.ownCloudServer
        guard (0...maximumOwnCloudUploadBytes).contains(byteCount) else { throw WebDAVFailure.responseLimit }
        guard Self.acceptsFileCopyName(name), let child = WebDAVServer.wireSegment(name) else { throw FileOperationFailure.invalidRequest }
        guard !page.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, name) }) else { throw WebDAVFailure.nameInUse }
        let target = parent.path + [child]
        let account = try WebDAVFolderIntent.accountBinding(client, provider: .ownCloudServer)
        let ancestors = try await client.folderCreationAncestors(of: parent.path)
        guard !ancestors.contains(where: { $0.instanceFileID == parentInstanceID }) else { throw WebDAVFailure.changed }
        func recheckParent() async throws {
            try await recheckingScope()
            try await client.recheckFolderCreationAncestors(ancestors)
            try await checkFileCopyParent(parent, client: client)
        }
        func checkDestination() async throws {
            try await recheckParent()
            guard try await client.inspectIfPresent(target) == nil else { throw WebDAVFailure.nameInUse }
            guard await current() else { throw WebDAVFailure.changed }
        }
        try await checkDestination()
        let data = try await read()
        guard data.count == byteCount else { throw WebDAVFailure.changed }
        let intent = WebDAVFileCopyIntent(version: 1, id: UUID(), account: account, path: parent.path, parentID: parentID,
            parentInstanceID: parentInstanceID, name: name, bytes: data.count, digest: Data(SHA256.hash(data: data)))
        let record = try await history.add(intent)
        func send(_ step: WebDAVChunkedUpload.Step) async throws -> WebDAVHTTPResponse {
            guard await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            return try await client.sendChunkedUpload(step, id: intent.id, to: target, byteCount: data.count, via: route)
        }
        var staged = false
        do {
            try await preparingSource()
            try await checkDestination()
            staged = true
            guard try await send(.start).status == 201 else { return .needsReview }
            for (index, offset) in stride(from: 0, to: data.count, by: route.chunkBytes).enumerated() {
                let end = min(offset + route.chunkBytes, data.count)
                guard try await send(.part(number: index + 1, bytes: data.subdata(in: offset..<end))).status == 201
                else { return .needsReview }
                await progress(end, data.count)
            }
            let tag = try await client.checkedChunkedUploadTag(intent.id, byteCount: data.count, via: route)
            guard try await read() == data else { throw WebDAVFailure.changed }
            try await checkDestination()
            let sent = try await send(.publish(stagedTag: tag))
            let scope = WebDAVUnsharedExport.ownCloudServer
            guard sent.status == 201, let id = sent.createdFileID, WebDAVResource.validFileID(id),
                  let result = try await client.inspectIfPresent(target), result.instanceFileID == id, scope.admitsFile(result),
                  original.map({ $0.fileID != result.fileID && $0.instanceFileID != result.instanceFileID }) != false,
                  result.byteCount == Int64(data.count),
                  try await client.readFile(result, upTo: maximumOwnCloudUploadBytes, unsharedExport: scope) == data
            else { return .needsReview }
            try await recheckParent()
            return await retireFileCopy(record, in: history) ? .created : .createdWithLocalRecord
        } catch {
            if staged { return .needsReview }
            guard await retireFileCopy(record, in: history) else { return .stoppedWithLocalRecord }
            throw error
        }
    }

    func stageAndPublishFileCopy(named name: String, in expected: WebDAVFolderPage, byteCount: Int,
        history: WebDAVFileCopyHistory, stagingIn stateDirectory: URL, distinctFrom original: WebDAVResource? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void,
        verifying readback: (@Sendable (Int, Int) async -> Void)? = nil,
        staging stage: @escaping @Sendable (ProviderTransferSpool) async throws -> ProviderStagedTransferBody,
        confirmingSource validate: @escaping @Sendable () async throws -> Void) async throws -> WebDAVFileCopyOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        let route: WebDAVChunkedUpload = page.folder.provider == .ownCloudServer ? .ownCloudServer : .nextcloud
        guard history.provider == route.provider, page.folder.provider == route.provider,
              route == .ownCloudServer ? page.canUploadOwnCloudFile && original == nil : page.canCreateFileCopy,
              let folder = page.observedFolder,
              let parentID = folder.fileID, let parentInstanceID = folder.instanceFileID,
              route.stagedByteRange.contains(byteCount) else { throw WebDAVFailure.fileCopyUnavailable }
        guard Self.acceptsFileCopyName(name), let child = WebDAVServer.wireSegment(name) else { throw FileOperationFailure.invalidRequest }
        guard !page.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, name) }) else { throw WebDAVFailure.nameInUse }
        let client = connection.dav, target = folder.path + [child]
        let account = try WebDAVFolderIntent.accountBinding(client, provider: route.provider)
        return try await run(deliveringSettlement: true) {
            let ancestors = try await client.folderCreationAncestors(of: folder.path)
            guard !ancestors.contains(where: { $0.instanceFileID == parentInstanceID }) else { throw WebDAVFailure.changed }
            try await Self.checkFileCopyParent(folder, client: client)
            guard try await client.inspectIfPresent(target) == nil else { throw WebDAVFailure.nameInUse }
            guard await current() else { throw WebDAVFailure.changed }
            let spool = try await ProviderTransferSpool.openWebDAVUpload(in: stateDirectory, expectedBytes: byteCount, route: route)
            do {
                let staged = try await stage(spool)
                guard staged.length == byteCount else { throw WebDAVFailure.changed }
                let intent = WebDAVFileCopyIntent(version: route.stagedRecordVersion, id: UUID(), account: account, path: folder.path, parentID: parentID,
                    parentInstanceID: parentInstanceID, name: name, bytes: staged.length, digest: staged.digest)
                let outcome = try await Self.publishChunkedFileCopy(staged, intent: intent, target: target, distinctFrom: original,
                    folder: folder, ancestors: ancestors, on: client, route: route, history: history, confirming: current, reporting: progress,
                    verifying: readback, confirmingSource: validate)
                await spool.closeAndDrain()
                return outcome
            } catch {
                await spool.closeAndDrain()
                throw error
            }
        }
    }

    static func publishChunkedFileCopy(_ staged: ProviderStagedTransferBody, intent: WebDAVFileCopyIntent,
        target: [String], distinctFrom original: WebDAVResource?, folder: WebDAVResource, ancestors: [WebDAVResource],
        on client: WebDAVClient, route: WebDAVChunkedUpload, history: WebDAVFileCopyHistory,
        confirming current: @MainActor @Sendable () -> Bool,
        reporting progress: @MainActor @Sendable (Int, Int) -> Void, verifying readback: (@Sendable (Int, Int) async -> Void)?,
        confirmingSource validate: @Sendable () async throws -> Void) async throws -> WebDAVFileCopyOutcome {
        func checkDestination() async throws {
            try await client.recheckFolderCreationAncestors(ancestors)
            guard try await client.inspectIfPresent(target) == nil else { throw WebDAVFailure.nameInUse }
            let parent = try await client.inspect(folder.path, collection: true)
            guard folder.matchesFolder(parent), parent.canCreateChildFile, await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
        }
        func send(_ step: WebDAVChunkedUpload.Step) async throws -> WebDAVHTTPResponse {
            guard await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            return try await client.sendChunkedUpload(step, id: intent.id, to: target, byteCount: staged.length, via: route)
        }

        let record = try await history.add(intent)
        var began = false
        do {
            try await checkDestination()
            try await validate()
            began = true
            let begin = try await send(.start)
            guard begin.status == 201 else { return .needsReview }
            let chunkSize = route.chunkBytes
            for (index, offset) in stride(from: 0, to: staged.length, by: chunkSize).enumerated() {
                guard await current() else { throw WebDAVFailure.changed }
                let end = min(offset + chunkSize, staged.length)
                let bytes = try await staged.readUploadPart(offset..<end, maximumBytes: chunkSize)
                let reply = try await send(.part(number: index + 1, bytes: bytes))
                guard reply.status == 201 else { return .needsReview }
                await progress(end, staged.length)
            }
            guard await current() else { throw WebDAVFailure.changed }
            let stagedTag = try await client.checkedChunkedUploadTag(intent.id, byteCount: staged.length, via: route)
            try await checkDestination()
            try await validate()
            let reply = try await send(.publish(stagedTag: stagedTag))
            guard reply.status == 201, let id = reply.createdFileID, WebDAVResource.validFileID(id),
                  let file = try await client.inspectIfPresent(target), file.instanceFileID == id,
                  route.exportScope.admitsFile(file), file.byteCount == Int64(staged.length),
                  original.map({ file.fileID != $0.fileID && file.instanceFileID != $0.instanceFileID }) != false,
                  try await client.hashStagedFileCopy(file, in: folder, route: route, whileCurrent: current,
                    receivedBytes: readback) == staged.digest
            else { return .needsReview }
            try await client.recheckFolderCreationAncestors(ancestors)
            try await Self.checkFileCopyParent(folder, client: client)
            return await Self.retireFileCopy(record, in: history) ? .created : .createdWithLocalRecord
        } catch {
            // The provider expires an abandoned staging folder. A local
            // receipt never grants another chunk, publish or provider delete.
            if began { return .needsReview }
            guard await Self.retireFileCopy(record, in: history) else { return .stoppedWithLocalRecord }
            throw error
        }
    }

    public func copyFromGoogleDrive(_ source: GoogleDriveNextcloudFileCopy, named name: String, in expected: WebDAVFolderPage,
                                    history: WebDAVFileCopyHistory,
                                    confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        guard source.destinationPage == expected.id, source.workspaceFormat?.matchesFilename(name) != false
        else { throw WebDAVFailure.changed }
        return try await copyFromConnectedFile(named: name, in: expected, history: history, confirming: current,
            reading: {
                guard let bytes = try await source.check(true, current) else { throw WebDAVFailure.changed }
                return bytes
            }, revalidating: { _ = try await source.check(false, current) })
    }

    public func copyFromOneDrive(_ source: OneDriveNextcloudSource, named name: String, in expected: WebDAVFolderPage,
                                 history: WebDAVFileCopyHistory,
                                 confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        try await copyFromConnectedFile(named: name, in: expected, history: history, confirming: current,
            reading: { try await source.read() }, revalidating: { try await source.revalidate() })
    }

    public func copyIncomingFolder(_ source: NextcloudIncomingFolderCopy, named name: String, in expected: WebDAVFolderPage,
        folders: WebDAVFolderHistory, copies: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> NextcloudFolderUploadReport {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canCreateFileCopy, displayed.id == source.destinationPage,
              let parent = displayed.observedFolder, let segment = WebDAVServer.wireSegment(name) else { throw WebDAVFailure.changed }
        let intent = try Self.folderCreationIntent(named: name, in: displayed, on: connection)
        guard source.files.isEmpty || WebDAVFolderIntent.supportsParent(intent.route + [segment])
        else { throw WebDAVFailure.folderCreationUnavailable }
        let client = connection.dav
        return try await run(deliveringSettlement: true) {
            let deadline = ContinuousClock.now + .seconds(90)
            let created = try await Self.publishCheckedFolder(intent, on: client, history: folders, confirming: current,
                revalidating: {
                    try await source.validate(before: deadline, confirming: current)
                    try await Self.checkFileCopyParent(parent, client: client)
                })
            guard created.outcome == .created, let folder = created.listing else {
                return .init(folder: created.outcome, contents: nil, needsSubfolderReview: false)
            }
            let target = connection.page(for: folder)
            let checkTarget: @Sendable () async throws -> Void = {
                try await Self.checkFileCopyParent(parent, client: client)
                try await Self.checkFileCopyParent(folder.subject, client: client)
            }
            let group = await CloudUploadGroup.perform(source.files, checkingSlot: { file in
                guard await current(), target.canCreateFileCopy, let child = WebDAVServer.wireSegment(file.name)
                else { throw WebDAVFailure.fileCopyUnavailable }
                try await checkTarget()
                guard try await client.inspectIfPresent(folder.subject.path + [child]) == nil else { throw WebDAVFailure.nameInUse }
            }, reporting: progress, writing: { file in
                let outcome = try await Self.publishCheckedFileCopy(named: file.name, in: target, client: client,
                    history: copies, confirming: current, reading: {
                        try await checkTarget()
                        return try await source.readFile(at: file.source, before: deadline, confirming: current)
                    }, confirmingSource: { _ in
                        try await source.validate(before: deadline, confirming: current)
                        try await checkTarget()
                    })
                return Self.uploadGroupOutcome(outcome)
            }, message: { error in
                if let issue = error as? GoogleDriveFailure { return issue.userMessage }
                if let issue = error as? OneDriveFailure { return issue.userMessage }
                if let issue = error as? DropboxFailure { return issue.userMessage }
                return (error as? WebDAVFailure ?? .unavailable).userMessage
            })
            return .init(folder: created.outcome, contents: group, needsSubfolderReview: false)
        }
    }

    public func copyFromAmazonS3(_ source: S3NextcloudCopySource, named name: String, in expected: WebDAVFolderPage,
                                history: WebDAVFileCopyHistory,
                                stagingIn stateDirectory: URL? = nil,
                                reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in },
                                confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        if source.requiresStaging {
            guard let stateDirectory else { throw WebDAVFailure.uploadStagingUnavailable }
            let bytes = source.byteCount
            return try await stageAndPublishFileCopy(named: name, in: expected, byteCount: bytes, history: history,
                stagingIn: stateDirectory, confirming: current, reporting: { sent, _ in progress(bytes + sent, 3 * bytes) },
                verifying: { read, _ in await progress(2 * bytes + read, 3 * bytes) }, staging: { spool in
                    try await source.stage(into: spool, confirming: current) { read, _ in await progress(read, 3 * bytes) }
                }, confirmingSource: { try await source.revalidate() })
        }
        return try await copyFromConnectedFile(named: name, in: expected, history: history, confirming: current,
            reading: { try await source.read() }, revalidating: { try await source.revalidate() })
    }

    public func copyFromDropbox(_ source: DropboxCopySource, named name: String, in expected: WebDAVFolderPage,
                                history: WebDAVFileCopyHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        guard source.requiresUnshared, (1...NextcloudUploadSource.maximumBytes).contains(source.byteCount)
        else { throw WebDAVFailure.unsupportedFile }
        return try await copyFromConnectedFile(named: name, in: expected, history: history, confirming: current,
            reading: { try await source.read() }, revalidating: { try await source.revalidate() })
    }

    public func copyFromPCloud(_ source: PCloudRESTCopySource, named name: String, in expected: WebDAVFolderPage,
        history: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        try await copyFromConnectedFile(named: name, in: expected, history: history, confirming: current,
            reading: { try await source.read(confirming: current) },
            revalidating: { try await source.revalidate(confirming: current) })
    }

    public func copyFromNextcloud(_ source: WebDAVCopySource, named name: String, in expected: WebDAVFolderPage,
                                  history: WebDAVFileCopyHistory,
                                  stagingIn stateDirectory: URL? = nil,
                                  reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in },
                                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        guard source.session !== self, source.page.canCopyToNextcloudFolder(source.item, destination: expected),
              let file = source.page.copyResources(for: source.item, upTo: NextcloudUploadSource.maximumSingleFileBytes)?.file
        else { throw WebDAVFailure.fileCopyUnavailable }
        if source.requiresNextcloudCopyStaging {
            guard let stateDirectory else { throw WebDAVFailure.uploadStagingUnavailable }
            let bytes = source.byteCount
            return try await stageAndPublishFileCopy(named: name, in: expected, byteCount: bytes, history: history,
                stagingIn: stateDirectory, distinctFrom: file, confirming: current,
                reporting: { sent, _ in progress(bytes + sent, 3 * bytes) },
                verifying: { read, _ in await progress(2 * bytes + read, 3 * bytes) }, staging: { spool in
                    try await source.session.stageConnectedNextcloudCopy(source, into: spool, confirming: current) { read, _ in
                        await progress(read, 3 * bytes)
                    }
                }, confirmingSource: { try await source.revalidate() })
        }
        return try await copyFromConnectedFile(named: name, in: expected, history: history, confirming: current,
            sourceIdentity: file, reading: { try await source.read() }, revalidating: { try await source.revalidate() })
    }

    public func ownCloudPaneCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage,
                                       to destination: WebDAVFolderPage) throws -> OwnCloudPaneCopySource {
        let (_, page) = try checkedFolderPage(expected)
        guard page.canCopyToOwnCloudFolder(item, destination: destination) else { throw WebDAVFailure.fileCopyUnavailable }
        return .init(session: self, page: page, item: item, destination: destination.id)
    }

    public func copyFromOwnCloud(_ source: OwnCloudPaneCopySource, named name: String, in expected: WebDAVFolderPage,
                                 history: WebDAVFileCopyHistory,
                                 confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard history.provider == .ownCloudServer, source.session !== self, source.destination == displayed.id,
              let resources = source.page.ownCloudPaneCopyResources(for: source.item, to: displayed)
        else { throw WebDAVFailure.fileCopyUnavailable }
        let client = connection.dav
        let scope = WebDAVUnsharedExport.ownCloudServer
        return try await run(deliveringSettlement: true) {
            try await source.session.requireCurrentOwnCloudPaneSource(source, destination: displayed)
            let ancestors = try await client.folderCreationAncestors(of: resources.parent.path)
            guard !ancestors.contains(where: { $0.instanceFileID == resources.parent.instanceFileID })
            else { throw WebDAVFailure.changed }
            @Sendable func readSource() async throws -> Data {
                try await source.session.requireCurrentOwnCloudPaneSource(source, destination: displayed)
                try await client.recheckFolderCreationAncestors(ancestors)
                let before = try await client.inspect(resources.parent.path, collection: true)
                guard resources.parent.matchesFolder(before), scope.admitsFolder(before) else { throw WebDAVFailure.changed }
                let bytes = try await client.readFile(resources.file, upTo: Self.maximumOwnCloudDuplicateBytes,
                    unsharedExport: scope, confirming: current)
                let after = try await client.inspect(resources.parent.path, collection: true)
                guard resources.parent.matchesFolder(after), scope.admitsFolder(after) else { throw WebDAVFailure.changed }
                try await client.recheckFolderCreationAncestors(ancestors)
                try await source.session.requireCurrentOwnCloudPaneSource(source, destination: displayed)
                return bytes
            }
            return try await Self.publishCheckedFileCopy(named: name, in: displayed, client: client, history: history,
                confirming: current, duplicating: resources.file, distinctFrom: resources.file, reading: readSource,
                confirmingSource: { bytes in
                    guard try await readSource() == bytes else { throw WebDAVFailure.changed }
                })
        }
    }

    func requireCurrentOwnCloudPaneSource(_ source: OwnCloudPaneCopySource, destination: WebDAVFolderPage) throws {
        let (_, page) = try checkedFolderPage(source.page)
        guard source.session === self, source.destination == destination.id,
              page.canCopyToOwnCloudFolder(source.item, destination: destination) else { throw WebDAVFailure.changed }
    }

    public func copyFromNextcloudTrash(_ source: NextcloudTrashCopySource, named name: String, in expected: WebDAVFolderPage,
        history: WebDAVFileCopyHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        guard source.session !== self, source.page.canCopyTrashToNextcloudFolder(source.item, destination: page),
              let parent = page.observedFolder else { throw WebDAVFailure.fileCopyUnavailable }
        let read: @Sendable () async throws -> Data = { try await source.session.readConnectedTrashCopy(source, confirming: current) }
        return try await createFileCopy(named: name, in: page, history: history, confirming: current, reading: read) { bytes in
            guard try await read() == bytes else { throw WebDAVFailure.changed }
            try await Self.checkFileCopyParent(parent, client: connection.dav)
        }
    }

    public func copyFolderFromNextcloud(_ source: NextcloudFolderCopySource, named name: String, in expected: WebDAVFolderPage,
        folders: WebDAVFolderHistory, copies: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> NextcloudFolderUploadReport {
        let (connection, displayed) = try checkedFolderPage(expected)
        let duplicate = source.session === self
        guard source.destinationPage == displayed.id,
              duplicate
                ? source.page.id == displayed.id && displayed.canDuplicateNextcloudFolder(source.item)
                : source.page.canCopyFolderToNextcloudFolder(source.item, destination: displayed),
              let parent = displayed.observedFolder, let segment = WebDAVServer.wireSegment(name)
        else { throw WebDAVFailure.fileCopyUnavailable }
        let intent = try Self.folderCreationIntent(named: name, in: displayed, on: connection)
        let intended = intent.route + [segment]
        let subfolders = source.snapshot.collections.dropFirst()
        let from = source.snapshot.folder.path
        guard source.files.isEmpty && subfolders.isEmpty || WebDAVFolderIntent.supportsParent(intended),
              source.files.allSatisfy({ file in
                  WebDAVFolderIntent.supportsParent(intended + file.source.path.dropFirst(from.count).dropLast())
              }) else { throw WebDAVFailure.folderCreationUnavailable }
        let originalObjects = source.snapshot.ancestors + source.snapshot.collections + source.snapshot.files
        let originalFileIDs = Set(originalObjects.compactMap(\.fileID))
        let originalInstanceIDs = Set(originalObjects.compactMap(\.instanceFileID))
        let acceptsDistinctFolder: @Sendable (WebDAVResource) -> Bool = { item in
            guard item.isIdentifiedUnsharedFolder, let id = item.fileID, let instance = item.instanceFileID else { return false }
            return !originalFileIDs.contains(id) && !originalInstanceIDs.contains(instance)
        }
        let client = connection.dav
        return try await run(deliveringSettlement: true) {
            let boundary = ContinuousClock.now + .seconds(60)
            try await Self.checkFileCopyParent(parent, client: client)
            guard try await client.inspectIfPresent(intended) == nil else { throw WebDAVFailure.nameInUse }
            let contents = try await source.session.checkedNextcloudFolderCopy(source, reading: .all, inWriter: duplicate,
                boundary: boundary, confirming: current)
            guard contents.count == source.files.count else { throw WebDAVFailure.changed }
            let checkSource: @Sendable () async throws -> Void = {
                _ = try await source.session.checkedNextcloudFolderCopy(source, reading: .none, inWriter: duplicate,
                    boundary: boundary, confirming: current)
            }
            let created = try await Self.publishCheckedFolder(intent, on: client, history: folders, confirming: current,
                acceptingCreated: acceptsDistinctFolder,
                revalidating: {
                    try await checkSource()
                    try await Self.checkFileCopyParent(parent, client: client)
                })
            guard created.outcome == .created, let folder = created.listing else {
                return .init(folder: created.outcome, contents: nil, needsSubfolderReview: false)
            }
            let root = connection.page(for: folder)
            var members = subfolders.map {
                CloudUploadGroup.File(name: $0.name + "/", bytes: 0, source: FolderCopyMember.folder($0))
            }
            members += zip(source.files, contents).map { file, bytes in
                let path = file.source.path.dropFirst(from.count).compactMap(\.removingPercentEncoding).joined(separator: "/")
                return CloudUploadGroup.File(name: path, bytes: file.bytes, source: FolderCopyMember.file(file.source, bytes))
            }
            var destinations: [[String]: WebDAVFolderPage] = [from: root]
            var needsFolderReview = false
            let group = await CloudUploadGroup.perform(members, checkingSlot: { _ in
                guard await current(), root.canCreateFileCopy, subfolders.isEmpty || root.canCreateFolder
                else { throw WebDAVFailure.fileCopyUnavailable }
            }, reporting: progress, writing: { member in
                switch member.source {
                case .folder(let child):
                    let request = try Self.folderCreationIntent(named: child.name, in: root, on: connection)
                    let occupied = destinations.values.compactMap(\.observedFolder)
                    let result = try await Self.publishCheckedFolder(request, on: client, history: folders, confirming: current,
                        acceptingCreated: { candidate in
                            acceptsDistinctFolder(candidate) && occupied.allSatisfy {
                                $0.fileID != candidate.fileID && $0.instanceFileID != candidate.instanceFileID
                            }
                        }, revalidating: {
                            try await checkSource()
                            try await Self.checkFileCopyParent(parent, client: client)
                            try await Self.checkFileCopyParent(folder.subject, client: client)
                        })
                    switch result.outcome {
                    case .created:
                        guard let listing = result.listing else { throw WebDAVFailure.changed }
                        destinations[child.path] = connection.page(for: listing)
                        return .verified
                    case .nameInUse: throw WebDAVFailure.nameInUse
                    case .acceptedByServer: throw WebDAVFailure.changed
                    case .createdWithLocalRecord: needsFolderReview = true; return .verifiedWithRecord
                    case .refusedWithLocalRecord: needsFolderReview = true; return .stoppedWithRecord
                    case .needsReview: needsFolderReview = true; return .unconfirmed
                    }
                case .file(let remote, let body):
                    let sourceParent = Array(remote.path.dropLast())
                    guard let target = destinations[sourceParent], let targetFolder = target.observedFolder else {
                        throw WebDAVFailure.changed
                    }
                    let checkTarget: @Sendable () async throws -> Void = {
                        try await Self.checkFileCopyParent(parent, client: client)
                        try await Self.checkFileCopyParent(folder.subject, client: client)
                        if sourceParent != from { try await Self.checkFileCopyParent(targetFolder, client: client) }
                    }
                    let outcome = try await Self.publishCheckedFileCopy(named: remote.name, in: target, client: client,
                        history: copies, confirming: current, distinctFrom: remote, reading: {
                            try await Self.checkFileCopyParent(parent, client: client)
                            return body
                        }, confirmingSource: { _ in
                            try await checkSource()
                            try await checkTarget()
                        })
                    return Self.uploadGroupOutcome(outcome)
                }
            }, message: { ($0 as? WebDAVFailure ?? .unavailable).userMessage })
            return .init(folder: created.outcome, contents: group, needsSubfolderReview: needsFolderReview)
        }
    }

    enum FolderCopyMember: Sendable {
        case folder(WebDAVResource)
        case file(WebDAVResource, Data)
    }

    func copyFromConnectedFile(named name: String, in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool, sourceIdentity: WebDAVResource? = nil,
        reading: @escaping @Sendable () async throws -> Data,
        revalidating: @escaping @Sendable () async throws -> Void) async throws -> WebDAVFileCopyOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        guard let parent = page.observedFolder, page.canCreateFileCopy else { throw WebDAVFailure.fileCopyUnavailable }
        return try await createFileCopy(named: name, in: page, history: history, confirming: current,
            distinctFrom: sourceIdentity, reading: reading) { _ in
            try await revalidating()
            try await Self.checkFileCopyParent(parent, client: connection.dav)
        }
    }

    public func uploadFileCopies(_ sources: [NextcloudUploadSource], in expected: WebDAVFolderPage,
                                excluding roots: [URL], history: WebDAVFileCopyHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool,
                                reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> CloudUploadGroupReport {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canCreateFileCopy, let folder = displayed.observedFolder else { throw WebDAVFailure.fileCopyUnavailable }
        let files = sources.map { CloudUploadGroup.File(name: $0.name, bytes: $0.byteCount, source: $0) }
        guard CloudUploadGroup.valid(files, acceptsName: Self.acceptsFileCopyName, matches: WebDAVFolderIntent.matchesName)
        else { throw WebDAVFailure.invalidUploadGroup }
        let client = connection.dav
        return try await run(deliveringSettlement: true) {
            try await Self.checkFileCopyParent(folder, client: client)
            return await CloudUploadGroup.perform(files, checkingSlot: { file in
                guard await current() else { throw WebDAVFailure.changed }
                guard let child = WebDAVServer.wireSegment(file.name) else { throw WebDAVFailure.invalidUploadGroup }
                guard !displayed.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, file.name) }),
                      try await client.inspectIfPresent(folder.path + [child]) == nil else { throw WebDAVFailure.nameInUse }
                try await file.source.validate(excluding: roots)
            }, reporting: progress, writing: { file in
                let read: @Sendable () async throws -> Data = { try await file.source.read(excluding: roots) }
                let outcome = try await Self.publishCheckedFileCopy(named: file.name, in: displayed,
                    client: client, history: history, confirming: current, reading: read, confirmingSource: { bytes in
                        guard try await read() == bytes else { throw WebDAVFailure.changed }
                    })
                return Self.uploadGroupOutcome(outcome)
            }, message: { ($0 as? WebDAVFailure ?? .unavailable).userMessage })
        }
    }

    public func uploadLocalFolder(_ source: NextcloudUploadFolder, named name: String, in expected: WebDAVFolderPage,
        excluding roots: [URL], folders: WebDAVFolderHistory, copies: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> NextcloudFolderUploadReport {
        let (connection, displayed) = try checkedFolderPage(expected)
        let classic = displayed.folder.provider == .ownCloudServer
        guard copies.provider == connection.provider, classic ? displayed.canUploadOwnCloudFolder : displayed.canCreateFileCopy
        else { throw WebDAVFailure.fileCopyUnavailable }
        let request = try Self.folderCreationIntent(named: name, in: displayed, on: connection)
        guard let nameSegment = WebDAVServer.wireSegment(name) else { throw FileOperationFailure.invalidRequest }
        let intended = request.route + [nameSegment]
        let local = source.folder
        let members = try Self.folderUploadMembers(in: local, parent: [], displayPrefix: "")
        guard members.allSatisfy({ WebDAVFolderIntent.supportsParent(intended + $0.source.parent) })
        else { throw WebDAVFailure.invalidUploadGroup }
        let client = connection.dav
        return try await run(deliveringSettlement: true) {
            try await source.validate(excluding: roots)
            let created = try await Self.publishCheckedFolder(request, on: client, history: folders, confirming: current,
                acceptingCreated: { !classic || $0.isIdentifiedUnsharedFolder },
                revalidating: { try await source.validate(excluding: roots) })
            guard let folder = created.listing else { return .init(folder: created.outcome, contents: nil, needsSubfolderReview: false) }
            let root = connection.page(for: folder)
            let checkRoot: @Sendable () async throws -> Void = {
                guard await current() else { throw WebDAVFailure.changed }
                let parent = try await client.inspect(request.route, collection: true)
                guard request.matchesParent(parent), !classic || parent.isIdentifiedUnsharedFolder else { throw WebDAVFailure.changed }
                try await Self.checkFileCopyParent(folder.subject, client: client)
            }
            var destinations: [[String]: WebDAVFolderPage] = [[]: root]
            var needsFolderReview = false
            let group = await CloudUploadGroup.perform(members, checkingSlot: { _ in
                guard await current(), classic ? root.canUploadOwnCloudFile : root.canCreateFileCopy,
                      local.subfolders.isEmpty || root.canCreateFolder
                else { throw WebDAVFailure.fileCopyUnavailable }
            }, reporting: progress, writing: { member in
                let parent = member.source.parent
                guard let target = destinations[parent] else { throw WebDAVFailure.changed }
                let checkedFolders = try (1..<(parent.count + 1)).map { length in
                    guard let folder = destinations[Array(parent.prefix(length))]?.observedFolder else { throw WebDAVFailure.changed }
                    return folder
                }
                let createsFolder: Bool = if case .folder = member.source { true } else { false }
                let checkTarget: @Sendable () async throws -> Void = {
                    try await checkRoot()
                    for folder in checkedFolders {
                        let observed = try await client.inspect(folder.path, collection: true)
                        guard folder.matchesFolder(observed), !classic || observed.isIdentifiedUnsharedFolder,
                              folder.path != target.folder.path
                            || (createsFolder ? observed.canCreateChildFolder : observed.canCreateChildFile) else { throw WebDAVFailure.changed }
                    }
                }
                switch member.source {
                case .folder(let child, let key, _):
                    let childRequest = try Self.folderCreationIntent(named: child.name, in: target, on: connection)
                    let occupied = destinations.values.compactMap(\.observedFolder)
                    let result = try await Self.publishCheckedFolder(childRequest, on: client, history: folders, confirming: current,
                        acceptingCreated: { candidate in
                            (!classic || candidate.isIdentifiedUnsharedFolder)
                                && request.parentID != candidate.fileID && request.parentInstanceID != candidate.instanceFileID
                                && occupied.allSatisfy { $0.fileID != candidate.fileID && $0.instanceFileID != candidate.instanceFileID }
                        },
                        revalidating: {
                            try await source.validate(excluding: roots)
                            try await checkTarget()
                        })
                    switch result.outcome {
                    case .created:
                        guard let listing = result.listing else { throw WebDAVFailure.changed }
                        destinations[parent + [key]] = connection.page(for: listing)
                        return .verified
                    case .nameInUse: throw WebDAVFailure.nameInUse
                    case .createdWithLocalRecord: needsFolderReview = true; return .verifiedWithRecord
                    case .acceptedByServer: throw WebDAVFailure.changed
                    case .refusedWithLocalRecord: needsFolderReview = true; return .stoppedWithRecord
                    case .needsReview: needsFolderReview = true; return .unconfirmed
                    }
                case .file(let file, let local, _):
                    let read: @Sendable () async throws -> Data = {
                        try await source.read(file.source, from: local, excluding: roots)
                    }
                    let outcome: WebDAVFileCopyOutcome
                    if classic {
                        outcome = try await Self.publishCheckedOwnCloudFile(named: file.name, byteCount: file.bytes, in: target,
                            on: client, history: copies, confirming: current, reading: read, preparingSource: {
                                try await source.validate(excluding: roots)
                            }, recheckingScope: checkTarget)
                    } else {
                        outcome = try await Self.publishCheckedFileCopy(named: file.name, in: target, client: client,
                            history: copies, confirming: current, reading: {
                                try await checkTarget()
                                return try await read()
                            }, confirmingSource: { expectedBytes in
                                guard try await read() == expectedBytes else { throw WebDAVFailure.changed }
                                try await checkTarget()
                            })
                    }
                    return Self.uploadGroupOutcome(outcome)
                }
            }, message: { ($0 as? WebDAVFailure ?? .unavailable).userMessage })
            return .init(folder: created.outcome, contents: group, needsSubfolderReview: needsFolderReview)
        }
    }

    enum LocalFolderMember: Sendable {
        case folder(ResidentUploadFolder, key: String, parent: [String])
        case file(CloudUploadGroup.File<ResidentLocalFileSource>, in: ResidentUploadFolder, parent: [String])

        var parent: [String] {
            switch self {
            case .folder(_, _, let path), .file(_, _, let path): path
            }
        }
    }

    static func folderUploadMembers(in folder: ResidentUploadFolder, parent: [String], displayPrefix: String) throws
        -> [CloudUploadGroup.File<LocalFolderMember>] {
        var members = folder.files.map {
            CloudUploadGroup.File<LocalFolderMember>(name: displayPrefix + $0.name, bytes: $0.bytes, source: .file($0, in: folder, parent: parent))
        }
        for child in folder.subfolders {
            guard let key = WebDAVServer.wireSegment(child.name) else { throw WebDAVFailure.invalidUploadGroup }
            let path = displayPrefix + child.name + "/"
            members.append(.init(name: path, bytes: 0, source: .folder(child, key: key, parent: parent)))
            members += try folderUploadMembers(in: child, parent: parent + [key], displayPrefix: path)
        }
        return members
    }

    static func uploadGroupOutcome(_ outcome: WebDAVFileCopyOutcome) -> CloudUploadGroup.Outcome {
        switch outcome {
        case .created: .verified
        case .createdWithLocalRecord: .verifiedWithRecord
        case .needsReview: .unconfirmed
        case .stoppedWithLocalRecord: .stoppedWithRecord
        }
    }

    public func createEmptyTextFile(named name: String, in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory,
                                    confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        guard Self.acceptsFileCopyName(name) else { throw FileOperationFailure.invalidRequest }
        if expected.folder.provider == .standard {
            return try await createStandardRootFile(named: name, in: expected, history: history, confirming: current,
                reading: { Data() }, confirmingSource: { _ in })
        }
        if expected.folder.provider == .ownCloudServer {
            return try await createOwnCloudFileCopy(nil, named: name, in: expected, excluding: [],
                history: history, confirming: current, reporting: { _, _ in })
        }
        return try await createFileCopy(named: name, in: expected, history: history, confirming: current,
            reading: { Data() }, confirmingSource: { _ in })
    }

    public func duplicateNextcloudFile(_ item: WebDAVItem, named name: String, in expected: WebDAVFolderPage,
        history: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        guard expected.folder.provider == .nextcloud else { throw WebDAVFailure.fileCopyUnavailable }
        return try await duplicateFile(item, named: name, in: expected, history: history, confirming: current)
    }

    public func duplicateFile(_ item: WebDAVItem, named name: String, in expected: WebDAVFolderPage,
        history: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        guard history.provider == connection.provider else { throw WebDAVFailure.fileCopyUnavailable }
        guard let file = page.duplicationResource(for: item) else { throw WebDAVFailure.unsupportedFile }
        guard Self.acceptsUnusedSiblingName(name, differingFrom: file.name) else { throw FileOperationFailure.invalidRequest }
        let scope: WebDAVUnsharedExport = connection.provider == .ownCloudServer ? .ownCloudServer : .classic
        let limit = scope == .ownCloudServer ? Self.maximumOwnCloudDuplicateBytes : NextcloudUploadSource.maximumBytes
        let read: @Sendable () async throws -> Data = {
            try await connection.dav.readFile(file, upTo: limit, unsharedExport: scope)
        }
        return try await createFileCopy(named: name, in: page, history: history, confirming: current, duplicating: file,
            reading: read, confirmingSource: { expected in
                guard try await read() == expected else { throw WebDAVFailure.changed }
            })
    }

    func createFileCopy(named name: String, in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool,
                                duplicating original: WebDAVResource? = nil,
                                distinctFrom sourceIdentity: WebDAVResource? = nil,
                                reading source: @escaping @Sendable () async throws -> Data,
                                confirmingSource: @escaping @Sendable (Data) async throws -> Void) async throws -> WebDAVFileCopyOutcome {
        let (connection, displayed) = try checkedFolderPage(expected)
        return try await run(deliveringSettlement: true) {
            try await Self.publishCheckedFileCopy(named: name, in: displayed, client: connection.dav, history: history,
                confirming: current, duplicating: original, distinctFrom: sourceIdentity ?? original,
                reading: source, confirmingSource: confirmingSource)
        }
    }

    func createStandardRootFile(named name: String, in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool, reading source: @escaping @Sendable () async throws -> Data,
        confirmingSource: @escaping @Sendable (Data) async throws -> Void) async throws -> WebDAVFileCopyOutcome {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canCreateStandardRootFile, history.provider == .standard, let root = displayed.standardRootFolder else {
            throw WebDAVFailure.fileCopyUnavailable
        }
        guard WebDAVFolderIntent.validName(name), let leaf = WebDAVServer.wireSegment(name) else {
            throw FileOperationFailure.invalidRequest
        }
        guard !displayed.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, name) }) else {
            throw WebDAVFailure.nameInUse
        }
        let client = connection.dav
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw WebDAVFailure.changed }
            let contents = try await source()
            guard contents.count <= Self.maximumStandardRootUploadBytes else { throw WebDAVFailure.responseLimit }
            let intent = StandardWebDAVRootIntent(root: root, name: name, contents: contents)
            let receipt = try await history.addStandardRoot(intent)
            var submitted = false
            do {
                let listing = try await client.list([])
                guard !listing.isIncomplete else { throw WebDAVFailure.changed }
                let occupied = listing.children.contains { WebDAVFolderIntent.matchesName($0.name, name) }
                guard !occupied, try await client.inspectIfPresent([leaf]) == nil else { throw WebDAVFailure.nameInUse }
                try await confirmingSource(contents)
                guard let before = try await client.standardRootFolderWitness(), intent.matchesRoot(before), before.canBind,
                      await current() else { throw WebDAVFailure.changed }
                try Task.checkCancellation()
                submitted = true
                let reply = try await client.createStandardRootFile(named: name, bytes: contents, at: before)
                if reply.status == 412 {
                    // A conditional refusal leaves no Traverse-created file.
                    submitted = false
                    throw WebDAVFailure.nameInUse
                }
                guard reply.status == 201, let returned = reply.etag.flatMap(WebDAVETag.init), returned.isStrong,
                      try await Self.checkStandardRootFile(intent, using: client, requiring: returned) == .matchingBytes
                else { return .needsReview }
                try Task.checkCancellation()
                return await Self.retireStandardRootFile(receipt, in: history) ? .created : .createdWithLocalRecord
            } catch {
                if submitted { return .needsReview }
                guard await Self.retireStandardRootFile(receipt, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    static func checkStandardRootFile(_ intent: StandardWebDAVRootIntent, using client: WebDAVClient,
        requiring tag: WebDAVETag? = nil) async throws -> WebDAVFileCopyState {
        guard let leaf = WebDAVServer.wireSegment(intent.name), let size = intent.bytes else {
            throw WebDAVFailure.activityUnavailable
        }
        guard let before = try await client.standardRootFolderWitness(), intent.matchesRoot(before) else { return .parentNotOpen }
        let observed = try await client.inspectIfPresent([leaf])
        let state: WebDAVFileCopyState
        if let observed, !observed.isFolder, observed.byteCount == Int64(size), observed.etag?.isStrong == true,
           tag.map({ $0 == observed.etag }) != false {
            let data = try await client.readFile(observed, upTo: Self.maximumStandardRootUploadBytes)
            state = intent.matchesContents(data) ? .matchingBytes : .otherItem
        } else {
            state = observed == nil ? .nameVacant : .otherItem
        }
        guard let after = try await client.standardRootFolderWitness(), intent.matchesRoot(after) else { return .parentNotOpen }
        return state
    }

    static func retireStandardRootFile(_ receipt: WebDAVFileCopyHistory.StandardRootReservation,
        in history: WebDAVFileCopyHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retireStandardRoot(receipt); return true }
            catch { return false }
        }.value
    }

    static func checkFileCopyParent(_ folder: WebDAVResource, client: WebDAVClient) async throws {
        let observed = try await client.inspect(folder.path, collection: true)
        guard folder.matchesFolder(observed), observed.canCreateChildFile else { throw WebDAVFailure.changed }
    }

    static func publishCheckedFileCopy(named name: String, in displayed: WebDAVFolderPage,
        client: WebDAVClient, history: WebDAVFileCopyHistory, confirming current: @MainActor @Sendable () -> Bool,
        duplicating original: WebDAVResource? = nil, distinctFrom sourceIdentity: WebDAVResource? = nil,
        reading source: @Sendable () async throws -> Data,
        confirmingSource: @Sendable (Data) async throws -> Void) async throws -> WebDAVFileCopyOutcome {
        let provider = displayed.folder.provider
        let classicDuplicate = displayed.canReceiveOwnCloudFileCopy && original != nil
        let scope: WebDAVUnsharedExport = classicDuplicate ? .ownCloudServer : .classic
        let maximum = classicDuplicate ? Self.maximumOwnCloudDuplicateBytes : NextcloudUploadSource.maximumBytes
        guard history.provider == provider, displayed.canCreateFileCopy || classicDuplicate, let folder = displayed.observedFolder,
              let parentID = folder.fileID, let parentInstanceID = folder.instanceFileID else { throw WebDAVFailure.fileCopyUnavailable }
        guard Self.acceptsFileCopyName(name), let child = WebDAVServer.wireSegment(name) else { throw FileOperationFailure.invalidRequest }
        guard !displayed.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, name) }) else { throw WebDAVFailure.nameInUse }
        let path = folder.path, destination = path + [child]
        let crossesFolders = original.map { !$0.path.dropLast().elementsEqual(path) } ?? false
        guard !crossesFolders || classicDuplicate else { throw WebDAVFailure.fileCopyUnavailable }
        let account = try WebDAVFolderIntent.accountBinding(client, provider: provider)
        let ancestors = try await client.folderCreationAncestors(of: path)
        guard !ancestors.contains(where: { $0.instanceFileID == parentInstanceID }) else { throw WebDAVFailure.changed }
        try await checkFileCopyParent(folder, client: client)
        guard try await client.inspectIfPresent(destination) == nil else { throw WebDAVFailure.nameInUse }
        guard await current() else { throw WebDAVFailure.changed }
        let bytes = try await source()
        guard bytes.count <= maximum else { throw WebDAVFailure.responseLimit }
        let version = bytes.count <= CloudUploadGroupReport.maximumFileBytes ? 1 : 2
        let intent = WebDAVFileCopyIntent(version: version, id: UUID(), account: account, path: path, parentID: parentID,
            parentInstanceID: parentInstanceID, name: name, bytes: bytes.count, digest: Data(SHA256.hash(data: bytes)))
        let record = try await history.add(intent)
        var submitted = false
        do {
            try await client.recheckFolderCreationAncestors(ancestors)
            try await checkFileCopyParent(folder, client: client)
            guard try await client.inspectIfPresent(destination) == nil else { throw WebDAVFailure.nameInUse }
            try await confirmingSource(bytes)
            if crossesFolders {
                try await client.recheckFolderCreationAncestors(ancestors)
                try await checkFileCopyParent(folder, client: client)
                guard try await client.inspectIfPresent(destination) == nil else { throw WebDAVFailure.nameInUse }
            }
            guard await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            submitted = true
            let reply: WebDAVHTTPResponse
            if let original { reply = try await client.duplicateFile(original, to: destination, scope: scope, withinParent: !crossesFolders) }
            else { reply = try await client.createFileCopy(destination, bytes: bytes) }
            if reply.status == 412 {
                // The named item could belong to a different request,
                // including a prior delivery whose response was lost.
                return .needsReview
            }
            guard reply.status == 201, let offeredID = reply.createdFileID, WebDAVResource.validFileID(offeredID),
                  let result = try await client.inspectIfPresent(destination), result.instanceFileID == offeredID,
                  scope.admitsFile(result), result.byteCount == Int64(bytes.count) else { return .needsReview }
            if let sourceIdentity, result.fileID == sourceIdentity.fileID || result.instanceFileID == sourceIdentity.instanceFileID {
                return .needsReview
            }
            guard try await client.readFile(result, upTo: maximum, unsharedExport: scope) == bytes
            else { return .needsReview }
            if classicDuplicate, let original {
                let stillOriginal = try await client.inspect(original.path, collection: false)
                guard scope.admitsFile(stillOriginal), original.matchesFileVersion(stillOriginal) else { return .needsReview }
            }
            try await client.recheckFolderCreationAncestors(ancestors)
            try await checkFileCopyParent(folder, client: client)
            return await Self.retireFileCopy(record, in: history) ? .created : .createdWithLocalRecord
        } catch {
            if submitted { return .needsReview }
            guard await Self.retireFileCopy(record, in: history) else { return .stoppedWithLocalRecord }
            throw error
        }
    }

    public func pendingFileCopies(in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory) async throws -> [WebDAVFileCopyReview] {
        let (connection, page) = try checkedFolderPage(expected)
        guard history.provider == connection.provider, page.canReviewFileCopies else { throw WebDAVFailure.fileCopyUnavailable }
        if let account = page.standardRootAccount {
            let result = try await history.pendingStandardRoots(account: account)
            _ = try checkedFolderPage(expected)
            return result
        }
        let account = try WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider)
        let result = try await history.pending(account: account)
        _ = try checkedFolderPage(expected)
        return result.filter {
            guard case .classic(let intent) = $0.record else { return false }
            return intent.path.starts(with: page.folder.path)
        }
    }

    public func checkFileCopy(_ review: WebDAVFileCopyReview, in expected: WebDAVFolderPage,
                              history: WebDAVFileCopyHistory) async throws -> WebDAVFileCopyState {
        if case .standardRoot(let intent) = review.record {
            let (connection, page) = try checkedFolderPage(expected)
            guard history.provider == .standard, page.standardRootAccount == intent.account else { throw WebDAVFailure.changed }
            let result = try await run {
                let receipt = try await history.reserveStandardRoot(intent)
                defer { withExtendedLifetime(receipt) {} }
                return try await Self.checkStandardRootFile(intent, using: connection.dav)
            }
            _ = try checkedFolderPage(expected)
            return result
        }
        let (client, page, intent) = try checkedFileCopyReview(review, in: expected, history: history)
        let ownCloud = page.folder.provider == .ownCloudServer
        let route: WebDAVChunkedUpload = ownCloud ? .ownCloudServer : .nextcloud
        let scope = route.exportScope
        let maximum = ownCloud ? Self.maximumOwnCloudDuplicateBytes : NextcloudUploadSource.maximumBytes
        let isRecordedParent = page.folder.path == intent.path
        guard let displayed = page.observedFolder, let child = WebDAVServer.wireSegment(intent.name) else { throw WebDAVFailure.changed }
        if isRecordedParent {
            guard intent.matchesParent(displayed) else { throw WebDAVFailure.changed }
        } else {
            guard !page.isIncomplete, scope.admitsFolder(displayed) else { return .parentNotOpen }
        }
        let result: WebDAVFileCopyState = try await run {
            let record = try await history.reserve(intent)
            defer { withExtendedLifetime(record) {} }
            let ancestors = try await client.folderCreationAncestors(of: intent.path)
            let parent = try await client.inspect(intent.path, collection: true)
            guard intent.matchesParent(parent) else { throw WebDAVFailure.changed }
            if !isRecordedParent {
                guard let anchor = ancestors.first(where: { $0.path == page.folder.path }), displayed.matchesFolder(anchor),
                      Set(ancestors.compactMap(\.fileID)).count == ancestors.count,
                      !ancestors.contains(where: { $0.fileID == parent.fileID || $0.instanceFileID == parent.instanceFileID })
                else { throw WebDAVFailure.changed }
            }
            let observed = try await client.inspectIfPresent(intent.path + [child])
            let state: WebDAVFileCopyState
            if let observed, scope.admitsFile(observed), observed.byteCount == Int64(intent.bytes), observed.etag?.isStrong == true {
                if !isRecordedParent, (ancestors + [parent]).contains(where: {
                    $0.fileID == observed.fileID || $0.instanceFileID == observed.instanceFileID
                }) { throw WebDAVFailure.changed }
                if intent.version == route.stagedRecordVersion {
                    let digest = try await client.hashStagedFileCopy(observed, in: parent, route: route)
                    state = digest == intent.digest ? .matchingBytes : .otherItem
                } else {
                    let bytes = try await client.readFile(observed, upTo: maximum, unsharedExport: scope)
                    state = intent.matches(bytes) ? .matchingBytes : .otherItem
                }
            } else { state = observed == nil ? .nameVacant : .otherItem }
            try await client.recheckFolderCreationAncestors(ancestors)
            guard try intent.matchesParent(await client.inspect(intent.path, collection: true)) else { throw WebDAVFailure.changed }
            return state
        }
        _ = try checkedFolderPage(expected)
        return result
    }

    public func clearFileCopy(_ review: WebDAVFileCopyReview, in expected: WebDAVFolderPage,
                              history: WebDAVFileCopyHistory) async throws {
        if case .standardRoot(let intent) = review.record {
            let (_, page) = try checkedFolderPage(expected)
            guard history.provider == .standard, page.standardRootAccount == intent.account else { throw WebDAVFailure.changed }
            try await run { try await history.retireStandardRoot(history.reserveStandardRoot(intent)) }
            return
        }
        let (_, _, intent) = try checkedFileCopyReview(review, in: expected, history: history)
        try await run { try await history.retire(history.reserve(intent)) }
    }

    func checkedFileCopyReview(_ review: WebDAVFileCopyReview, in expected: WebDAVFolderPage,
                                       history: WebDAVFileCopyHistory) throws -> (WebDAVClient, WebDAVFolderPage, WebDAVFileCopyIntent) {
        let (connection, page) = try checkedFolderPage(expected)
        guard case .classic(let intent) = review.record, history.provider == connection.provider, page.canReviewFileCopies,
              intent.path.starts(with: page.folder.path),
              try WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider) == intent.account else {
            throw WebDAVFailure.changed
        }
        let route: WebDAVChunkedUpload = connection.provider == .ownCloudServer ? .ownCloudServer : .nextcloud
        guard route.readsRecord(version: intent.version) else { throw WebDAVFailure.activityUnavailable }
        return (connection.dav, page, intent)
    }

    static func retireFileCopy(_ receipt: WebDAVFileCopyHistory.Reservation, in history: WebDAVFileCopyHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(receipt); return true }
            catch { return false }
        }.value
    }

    public func renameNextcloudFile(_ item: WebDAVItem, to name: String, in expected: WebDAVFolderPage,
        history: WebDAVFileRenameHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileRenameOutcome {
        guard expected.folder.provider == .nextcloud else { throw WebDAVFailure.renameUnavailable }
        return try await renameFile(item, to: name, in: expected, history: history, confirming: current)
    }

    public func renameFile(_ item: WebDAVItem, to name: String, in expected: WebDAVFolderPage, history: WebDAVFileRenameHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileRenameOutcome {
        let (connection, displayed) = try checkedFolderPage(expected)
        let provider = connection.provider
        guard history.provider == provider, let file = displayed.renameResource(for: item), let folder = displayed.observedFolder,
              let parentID = folder.fileID, let parentInstanceID = folder.instanceFileID,
              let fileID = file.fileID, let fileInstanceID = file.instanceFileID, let size = file.byteCount, let tag = file.etag
        else { throw WebDAVFailure.renameUnavailable }
        guard Self.acceptsUnusedSiblingName(name, differingFrom: file.name), let child = WebDAVServer.wireSegment(name)
        else { throw FileOperationFailure.invalidRequest }
        guard !displayed.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, name) })
        else { throw WebDAVFailure.nameInUse }
        let client = connection.dav, destination = folder.path + [child]
        let account = try WebDAVFolderIntent.accountBinding(client, provider: provider)
        let intent = WebDAVFileRenameIntent(version: 1, id: UUID(), account: account, path: folder.path,
            parentID: parentID, parentInstanceID: parentInstanceID, fileID: fileID, fileInstanceID: fileInstanceID,
            previous: file.name, proposed: name, byteCount: size, validator: WebDAVFileRenameIntent.digest(tag))
        return try await run(deliveringSettlement: true) {
            let ancestors = try await client.folderCreationAncestors(of: folder.path)
            guard !ancestors.contains(where: { $0.instanceFileID == parentInstanceID }) else { throw WebDAVFailure.changed }
            func checkParent() async throws {
                try await client.recheckFolderCreationAncestors(ancestors)
                let parent = try await client.inspect(folder.path, collection: true)
                guard intent.matchesParent(parent), parent.canCreateChildFile else { throw WebDAVFailure.changed }
            }
            func checkRename() async throws -> WebDAVResource {
                try await checkParent()
                guard try await client.inspectIfPresent(destination) == nil else { throw WebDAVFailure.nameInUse }
                let current = try await client.inspect(file.path, collection: false)
                guard current.canRenameFile(on: provider), intent.matchesOrigin(current, on: provider) else { throw WebDAVFailure.changed }
                return current
            }
            return try await Self.performFileLocationChange(intent, history: history, confirming: current, checking: checkRename) { currentSource in
                let result = try await client.renameFile(currentSource, to: destination, on: provider)
                guard result.status == 201, result.createdFileID == fileInstanceID,
                      try await client.inspectIfPresent(file.path) == nil,
                      let target = try await client.inspectIfPresent(destination), intent.matchesTarget(target, on: provider) else { return false }
                try await checkParent()
                return true
            }
        }
    }

    public func moveNextcloudFile(_ item: WebDAVItem, in expected: WebDAVFolderPage, to receiving: WebDAVFolderPage,
                                  history: WebDAVFileRenameHistory,
                                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileRenameOutcome {
        guard expected.folder.provider == .nextcloud else { throw WebDAVFailure.renameUnavailable }
        return try await moveFile(item, in: expected, to: receiving, history: history, confirming: current)
    }

    public func moveFile(_ item: WebDAVItem, in expected: WebDAVFolderPage, to receiving: WebDAVFolderPage,
                         history: WebDAVFileRenameHistory,
                         confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileRenameOutcome {
        let (connection, displayed) = try checkedFolderPage(expected)
        let provider = connection.provider
        guard history.provider == provider, let selected = displayed.moveSource(for: item, to: receiving),
              let parentID = selected.original.fileID, let parentInstanceID = selected.original.instanceFileID,
              let receiverID = selected.target.fileID, let receiverInstanceID = selected.target.instanceFileID,
              let fileID = selected.file.fileID, let fileInstanceID = selected.file.instanceFileID,
              let size = selected.file.byteCount, let tag = selected.file.etag, let name = selected.file.path.last else {
            throw WebDAVFailure.renameUnavailable
        }
        guard !receiving.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, selected.file.name) }) else { throw WebDAVFailure.nameInUse }
        let client = connection.dav, destination = selected.target.path + [name]
        let account = try WebDAVFolderIntent.accountBinding(client, provider: provider)
        let intent = WebDAVFileRenameIntent(version: 2, id: UUID(), account: account, path: selected.original.path,
            parentID: parentID, parentInstanceID: parentInstanceID, fileID: fileID, fileInstanceID: fileInstanceID,
            previous: selected.file.name, proposed: selected.file.name, byteCount: size, validator: WebDAVFileRenameIntent.digest(tag),
            receivingParent: .init(path: selected.target.path, id: receiverID, instanceID: receiverInstanceID))
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw WebDAVFailure.changed }
            let parents = try await Self.ownedMoveParents(intent, on: provider, using: client)
            func checkParents() async throws {
                _ = try await Self.ownedMoveParents(intent, on: provider, using: client, matching: parents)
            }
            return try await Self.performFileLocationChange(intent, history: history, confirming: current, checking: {
                try await checkParents()
                guard try await client.inspectIfPresent(destination) == nil else { throw WebDAVFailure.nameInUse }
                guard let source = try await client.inspectOwnedClassicResource(selected.file.path, folder: false, on: provider),
                      source.canMoveFile(on: provider), intent.matchesOrigin(source, on: provider) else { throw WebDAVFailure.changed }
                return source
            }) { source in
                let result = try await client.moveFile(source, to: destination, on: provider)
                guard result.status == 201, result.createdFileID == fileInstanceID,
                      try await client.inspectIfPresent(source.path) == nil,
                      let target = try await client.inspectOwnedClassicResource(destination, folder: false, on: provider),
                      intent.matchesTarget(target, on: provider)
                else { return false }
                try await checkParents()
                return true
            }
        }
    }

    static func performFileLocationChange(_ intent: WebDAVFileRenameIntent, history: WebDAVFileRenameHistory,
        confirming current: @MainActor @Sendable () -> Bool, checking check: () async throws -> WebDAVResource,
        submitting submit: (WebDAVResource) async throws -> Bool) async throws -> WebDAVFileRenameOutcome {
        _ = try await check()
        guard await current() else { throw WebDAVFailure.changed }
        let record = try await history.add(intent)
        var submitted = false
        do {
            let source = try await check()
            guard await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            submitted = true
            guard try await submit(source) else { return .needsReview }
            return await retireRenameRecord(record, in: history) ? .renamed : .renamedWithLocalRecord
        } catch {
            if submitted { return .needsReview }
            guard await retireRenameRecord(record, in: history) else { return .stoppedWithLocalRecord }
            throw error
        }
    }

    static func ownedMoveParents(_ intent: WebDAVFileRenameIntent, on provider: WebDAVProvider, using client: WebDAVClient,
        matching expected: [[String]: WebDAVResource]? = nil) async throws -> [[String]: WebDAVResource] {
        let original = intent.originalParent, destination = intent.targetParent
        let paths = Set([original.path, destination.path].flatMap { path in
            (0...path.count).map { Array(path.prefix($0)) }
        }).sorted { $0.count == $1.count ? $0.lexicographicallyPrecedes($1) : $0.count < $1.count }
        var parents: [[String]: WebDAVResource] = [:], identities: Set<String> = []
        for path in paths {
            guard let folder = try await client.inspectOwnedClassicResource(path, folder: true, on: provider), let id = folder.instanceFileID,
                  identities.insert(id).inserted,
                  expected.map({ $0[path]?.matchesFolder(folder) == true }) != false,
                  path != original.path || original.matches(folder),
                  path != destination.path || destination.matches(folder) && folder.canCreateChildFile
            else { throw WebDAVFailure.changed }
            parents[path] = folder
        }
        return parents
    }

    public func pendingFileRenames(in expected: WebDAVFolderPage, history: WebDAVFileRenameHistory) async throws -> [WebDAVFileRenameReview] {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canReviewFileRenames, history.provider == connection.provider else { throw WebDAVFailure.renameUnavailable }
        let result = try await history.pending(account: WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider))
        _ = try checkedFolderPage(expected)
        return result.filter { record in
            (!record.intent.isMove || connection.provider.usesClassicFileAPIs)
                && (page.folder.isRoot || record.intent.involves(page.folder.path))
        }
    }

    public func checkFileRename(_ review: WebDAVFileRenameReview, in expected: WebDAVFolderPage,
                                history: WebDAVFileRenameHistory) async throws -> WebDAVFileRenameState {
        let (client, page) = try checkedFileRename(review, in: expected, history: history)
        let provider = page.folder.provider
        let intent = review.intent
        guard let from = WebDAVServer.wireSegment(intent.previous), let to = WebDAVServer.wireSegment(intent.proposed)
        else { throw WebDAVFailure.activityUnavailable }
        if intent.isMove {
            guard let shown = page.observedFolder, intent.originalParent.matches(shown) || intent.targetParent.matches(shown)
            else { return .parentNotOpen }
            let outcome: WebDAVFileRenameState = try await run {
                let record = try await history.reserve(review)
                defer { withExtendedLifetime(record) {} }
                let parents = try await Self.ownedMoveParents(intent, on: provider, using: client)
                let original = try await client.inspectOwnedClassicResource(intent.path + [from], folder: false, on: provider, allowsMissing: true)
                let moved = try await client.inspectOwnedClassicResource(intent.targetParent.path + [to], folder: false, on: provider, allowsMissing: true)
                _ = try await Self.ownedMoveParents(intent, on: provider, using: client, matching: parents)
                if original == nil, let moved, intent.matchesTarget(moved, on: provider) { return .newNameVisible }
                if let original, intent.matchesOrigin(original, on: provider), moved?.instanceFileID != intent.fileInstanceID { return .originalVisible }
                return .changed
            }
            _ = try checkedFileRename(review, in: expected, history: history)
            return outcome
        }
        guard page.folder.path == intent.path, let parent = page.observedFolder, intent.matchesParent(parent)
        else { return .parentNotOpen }
        let outcome: WebDAVFileRenameState = try await run {
            let record = try await history.reserve(review)
            defer { withExtendedLifetime(record) {} }
            let ancestors = provider == .ownCloudServer ? try await client.folderCreationAncestors(of: parent.path) : []
            try await Self.checkCopyParent(parent, using: client)
            let original = try await client.inspectIfPresent(intent.path + [from])
            let renamed = try await client.inspectIfPresent(intent.path + [to])
            try await Self.checkCopyParent(parent, using: client)
            try await client.recheckFolderCreationAncestors(ancestors)
            if original == nil, let renamed, intent.matchesTarget(renamed, on: provider) { return .newNameVisible }
            if let original, intent.matchesOrigin(original, on: provider),
               renamed?.instanceFileID != intent.fileInstanceID { return .originalVisible }
            return .changed
        }
        _ = try checkedFileRename(review, in: expected, history: history)
        return outcome
    }

    public func clearFileRename(_ review: WebDAVFileRenameReview, in expected: WebDAVFolderPage,
                                 history: WebDAVFileRenameHistory) async throws {
        _ = try checkedFileRename(review, in: expected, history: history)
        let record = try await history.reserve(review)
        _ = try checkedFileRename(review, in: expected, history: history)
        try await history.retire(record)
    }

    func checkedFileRename(_ review: WebDAVFileRenameReview, in expected: WebDAVFolderPage, history: WebDAVFileRenameHistory)
        throws -> (WebDAVClient, WebDAVFolderPage) {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canReviewFileRenames, history.provider == connection.provider,
              !review.intent.isMove || connection.provider.usesClassicFileAPIs,
              page.folder.isRoot || review.intent.involves(page.folder.path),
              try WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider) == review.intent.account
        else { throw WebDAVFailure.changed }
        return (connection.dav, page)
    }

    static func retireRenameRecord(_ record: WebDAVFileRenameHistory.Reservation, in history: WebDAVFileRenameHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(record); return true }
            catch { return false }
        }.value
    }

    func checkedFolderPage(_ expected: WebDAVFolderPage) throws -> (Connection, WebDAVFolderPage) {
        try Task.checkCancellation()
        guard let connection, connection.id == expected.folder.connectionID, connection.provider == expected.folder.provider,
              let page, page.id == expected.id else { throw WebDAVFailure.changed }
        return (connection, page)
    }

    static func retireFolderRecord(_ receipt: WebDAVFolderHistory.Reservation, in history: WebDAVFolderHistory) async -> Bool {
        // Once the provider outcome is known, local cleanup can drain even
        // if the originating window has stopped waiting for it.
        await Task.detached(priority: .utility) {
            do { try await history.retire(receipt); return true }
            catch { return false }
        }.value
    }

    func checkedTrashFile(_ item: WebDAVItem, in expected: WebDAVFolderPage, allowingStaging: Bool = false)
        throws -> (Connection, NextcloudTrashEntry) {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, page.folder.isTrash,
              let row = page.items.first(where: { $0.id == item.id }), let selected = row.trashed,
              selected.canDownloadCopy || allowingStaging && !page.isIncomplete && selected.canDownloadStagedCopy
        else { throw WebDAVFailure.unsupportedFile }
        return (connection, selected)
    }

}
