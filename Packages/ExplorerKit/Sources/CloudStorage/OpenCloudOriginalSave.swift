import Foundation

/// Original saves address one existing file by ID in the Personal space
/// root or one direct child folder.
struct OpenCloudOriginalSave: Sendable {
    let client: WebDAVClient
    let intent: WebDAVOriginalSaveIntent

    static func readDraft(_ file: WebDAVResource, in parent: WebDAVResource, using client: WebDAVClient) async throws -> Data {
        guard parent.path.count <= 1, parent.path.isEmpty || client.credential.appCredential != nil,
              file.path.dropLast().elementsEqual(parent.path), let id = file.spaceBrowserFileID,
              let scope = client.folderDownloadScope(for: .openCloud), scope.admitsFolder(parent), scope.admitsFile(file)
        else { throw WebDAVFailure.originalSaveUnavailable }
        func checkLocation() async throws {
            try await checkPersonalRoot(for: parent.path, in: scope, using: client)
            let currentParent = try await client.inspect(parent.path, collection: true)
            let current = try await client.inspect(file.path, collection: false)
            let addressed = try await client.inspectOpenCloudOriginal(id: id)
            guard parent.matchesFolder(currentParent), scope.admitsFolder(currentParent), file.matchesFileVersion(current),
                  scope.admitsFile(current), sameVersion(addressed.file, file) else { throw WebDAVFailure.changed }
        }
        try await client.checkAppTokenPersonalSpace(scope)
        if !parent.path.isEmpty { try await checkReportedSharing(file, in: parent, using: client) }
        try await checkLocation()
        let bytes = try await client.readOpenCloudOriginal(file)
        try await checkLocation()
        return bytes
    }

    func perform(opened: WebDAVResource, edited: Data, history: WebDAVOriginalSaveHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> (outcome: WebDAVOriginalSaveOutcome, unlockedFile: WebDAVResource?) {
        guard edited.count <= WebDAVSession.maximumTextBytes else { throw WebDAVFailure.unsupportedText }
        let (parent, scope) = try await checkParent()
        let before = try await inspectLocation(in: scope)
        guard before.lock == .unlocked else { throw WebDAVFailure.originalLocked }
        guard opened.matchesFileVersion(before.file), before.file.canUpdateOriginal(on: .openCloud),
              WebDAVOriginalSaveIntent.digest(try await client.readOpenCloudOriginal(before.file)) == intent.openedDigest
        else { throw WebDAVFailure.changed }
        try await Self.checkReportedSharing(before.file, in: parent, using: client)
        guard await current() else { throw WebDAVFailure.changed }
        let record = try await history.add(intent)
        let lockedAt: ContinuousClock.Instant
        do {
            _ = try await checkParent()
            let confirmed = try await inspectLocation(in: scope)
            guard confirmed.lock == .unlocked, opened.matchesFileVersion(confirmed.file),
                  confirmed.file.canUpdateOriginal(on: .openCloud), await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            lockedAt = .now
        } catch {
            guard await WebDAVOriginalSaveHistory.finish(record, in: history) else { return (.needsReview, nil) }
            throw error
        }
        guard let reply = try? await client.lockOpenCloudOriginal(opened) else { return (.needsReview, nil) }
        if [404, 409, 412, 423].contains(reply.status), reply.lockToken == nil {
            guard await WebDAVOriginalSaveHistory.finish(record, in: history) else { return (.needsReview, nil) }
            throw reply.status == 423 ? WebDAVFailure.originalLocked : WebDAVFailure.changed
        }
        guard reply.status == 200, let token = reply.lockToken.flatMap(WebDAVWriteLockToken.init(openCloudHeader:))
        else { return (.needsReview, nil) }

        var refusedBeforeWrite: (any Error)?
        let settlement: WebDAVHTTPResponse?
        do {
            let seconds = try client.checkOpenCloudAcquiredLock(reply, token: token)
            let deadline = lockedAt.advanced(by: .seconds(seconds))
            let live = try await inspectLocation(in: scope)
            guard live.lock.belongs(to: token), opened.matchesFileVersion(live.file),
                  WebDAVOriginalSaveIntent.digest(try await client.readOpenCloudOriginal(live.file)) == intent.openedDigest
            else { throw WebDAVFailure.changed }
            try await Self.checkReportedSharing(live.file, in: parent, using: client)
            _ = try await checkParent()
            let late = try await inspectLocation(in: scope)
            guard case .token(let observed, let remaining?) = late.lock, observed == token, remaining > 2,
                  opened.matchesFileVersion(late.file), late.file.canUpdateOriginal(on: .openCloud), await current(),
                  ContinuousClock.now.advanced(by: .seconds(2)) < deadline else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            // An unconfirmed PUT leaves the short lease to expire. Releasing
            // the token immediately could race a provider still handling PUT.
            guard let answer = try? await client.replaceOpenCloudOriginal(late.file, using: token, bytes: edited),
                  [204, 412, 423].contains(answer.status)
            else { return (.needsReview, nil) }
            settlement = answer
        } catch {
            refusedBeforeWrite = error
            settlement = nil
        }
        let released = await Task.detached(priority: .utility) { await releaseIfOwned(token) }.value
        guard released else { return (.needsReview, nil) }
        if let refusedBeforeWrite {
            guard await WebDAVOriginalSaveHistory.finish(record, in: history) else { return (.needsReview, nil) }
            throw refusedBeforeWrite
        }
        guard let settlement, let final = try? await checkCurrentVersion() else { return (.needsReview, nil) }
        if [412, 423].contains(settlement.status), final.state == .matchesOpenedVersion {
            guard await WebDAVOriginalSaveHistory.finish(record, in: history) else { return (.needsReview, nil) }
            throw settlement.status == 423 ? WebDAVFailure.originalLocked : WebDAVFailure.changed
        }
        guard settlement.status == 204, settlement.createdFileID.map({ $0 == intent.fileID }) != false,
              let file = final.file, let tag = file.etag, tag != opened.etag, tag.value == settlement.etag else {
            return (.needsReview, nil)
        }
        guard await WebDAVOriginalSaveHistory.finish(record, in: history) else { return (.savedWithLocalRecord, nil) }
        return (.saved, file)
    }

    func checkCurrent() async throws -> WebDAVOriginalSaveState { try await checkCurrentVersion().state }

    private func checkCurrentVersion() async throws -> (state: WebDAVOriginalSaveState, file: WebDAVResource?) {
        let (parent, scope) = try await checkParent()
        let initial: WebDAVOriginalObservation
        do { initial = try await inspectLocation(in: scope) }
        catch WebDAVFailure.changed { return (.changed, nil) }
        guard initial.lock == .unlocked else { return (.locked, nil) }
        let bytes = try await client.readOpenCloudOriginal(initial.file)
        try await Self.checkReportedSharing(initial.file, in: parent, using: client)
        let final = try await inspectLocation(in: scope)
        guard final.lock == .unlocked else { return (.locked, nil) }
        guard initial.file.matchesFileVersion(final.file) else { return (.changed, nil) }
        if !intent.folder.isEmpty { _ = try await checkParent() }
        let digest = WebDAVOriginalSaveIntent.digest(bytes)
        if digest == intent.submittedDigest { return (.matchesDraft, final.file) }
        return (digest == intent.openedDigest ? .matchesOpenedVersion : .changed, nil)
    }

    private func checkParent() async throws -> (WebDAVResource, WebDAVUnsharedExport) {
        guard intent.folder.count <= 1, let scope = client.folderDownloadScope(for: .openCloud) else { throw WebDAVFailure.changed }
        try await client.checkAppTokenPersonalSpace(scope)
        try await Self.checkPersonalRoot(for: intent.folder, in: scope, using: client)
        let parent = try await client.inspect(intent.folder, collection: true)
        guard scope.admitsFolder(parent), intent.matchesParent(parent) else { throw WebDAVFailure.changed }
        return (parent, scope)
    }

    private func inspectLocation(in scope: WebDAVUnsharedExport) async throws -> WebDAVOriginalObservation {
        let addressed = try await client.inspectOpenCloudOriginal(id: intent.fileID)
        let named = try await client.inspect(intent.filePath, collection: false)
        guard intent.matchesFile(named, on: .openCloud), scope.admitsFile(named), Self.sameVersion(addressed.file, named) else {
            throw WebDAVFailure.changed
        }
        return .init(file: named, lock: addressed.lock)
    }

    private static func checkPersonalRoot(for parent: [String], in scope: WebDAVUnsharedExport, using client: WebDAVClient) async throws {
        guard !parent.isEmpty else { return }
        let root = try await client.inspect([], collection: true)
        guard root.path.isEmpty, scope.admitsFolder(root) else { throw WebDAVFailure.changed }
    }

    private static func checkReportedSharing(_ file: WebDAVResource, in parent: WebDAVResource, using client: WebDAVClient) async throws {
        let report = try await client.inspectOpenCloudSharing(file, parent: parent)
        guard report.locations.count == parent.path.count + 2, report.locations.allSatisfy({ $0.reportedGrants == 0 })
        else { throw WebDAVFailure.originalSaveUnavailable }
    }

    private func releaseIfOwned(_ token: WebDAVWriteLockToken) async -> Bool {
        do {
            guard let scope = client.folderDownloadScope(for: .openCloud) else { return false }
            try await client.checkAppTokenPersonalSpace(scope)
            // Release only the token returned for this ID, even if a remote
            // actor moved the file during the review.
            guard try await client.inspectOpenCloudOriginal(id: intent.fileID).lock.belongs(to: token),
                  try await client.unlockOpenCloudOriginal(id: intent.fileID, using: token) else { return false }
            return try await client.inspectOpenCloudOriginal(id: intent.fileID).lock == .unlocked
        } catch { return false }
    }

    private static func sameVersion(_ addressed: WebDAVResource, _ named: WebDAVResource) -> Bool {
        addressed.spaceBrowserFileID == named.spaceBrowserFileID && addressed.spaceBrowserFileID != nil
            && addressed.etag == named.etag && addressed.byteCount == named.byteCount
    }
}
