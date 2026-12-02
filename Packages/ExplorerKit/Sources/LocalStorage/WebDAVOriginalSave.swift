import CryptoKit
import ExplorerCore
import Foundation

struct WebDAVWriteLockToken: Equatable, Sendable, CustomReflectable {
    let header: String
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    init?(_ header: String) {
        let prefix = "<opaquelocktoken:"
        guard (prefix.count + 2...192).contains(header.utf8.count), header.hasPrefix(prefix), header.last == ">",
              header.dropFirst(prefix.count).dropLast().utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
              }) else { return nil }
        self.header = header
    }

    init?(openCloudHeader header: String) {
        let prefix = "<urn:uuid:"
        guard header.hasPrefix(prefix), header.last == ">" else { return nil }
        let value = header.dropFirst(prefix.count).dropLast()
        guard value.utf8.count == 36, let id = UUID(uuidString: String(value)), id.uuidString.lowercased() == value else { return nil }
        self.header = header
    }
}

struct WebDAVOriginalObservation: Sendable {
    static let maximumLockSeconds = 30

    enum Lock: Sendable, Equatable {
        case unlocked, token(WebDAVWriteLockToken, seconds: Int?), other
        func belongs(to token: WebDAVWriteLockToken) -> Bool {
            if case .token(let observed, _) = self { observed == token } else { false }
        }
    }

    let file: WebDAVResource
    let lock: Lock
}

extension WebDAVResource {
    func canReadOriginal(on provider: WebDAVProvider) -> Bool {
        if provider == .openCloud {
            return canReadFile(upTo: WebDAVSession.maximumTextBytes) && spaceBrowserFileID != nil
                && permissions.map { $0.contains("R") && !$0.contains(where: { "SMX".contains($0) }) } == true
        }
        guard provider.usesClassicFileAPIs, canReadFile(upTo: WebDAVSession.maximumTextBytes) else { return false }
        if provider == .ownCloudServer {
            return WebDAVUnsharedExport.ownCloudServer.admitsFile(self) && permissions?.contains("R") == true
        }
        return canExportUnsharedFile
    }

    func canUpdateOriginal(on provider: WebDAVProvider) -> Bool {
        canReadOriginal(on: provider) && permissions?.contains("W") == true
    }
}

struct WebDAVOriginalSaveIntent: PrivateProviderIntent {
    static let maximumBytes = 8_192
    let version: Int
    let id: UUID
    let account: Data
    let folder: [String]
    let parentID: String
    let parentInstanceID: String
    let fileID: String
    let fileInstanceID: String
    let name: String
    let openedValidator: Data
    let openedDigest: Data
    let submittedDigest: Data
    let earlierVersionID: String?

    private enum CodingKeys: String, CodingKey {
        case version, id, account, folder, parentID, parentInstanceID, fileID, fileInstanceID, name, openedValidator, openedDigest, submittedDigest
        case earlierVersionID
    }

    var recordName: String { "original-save-" + id.uuidString + ".json" }
    var filePath: [String] { folder + [WebDAVServer.wireSegment(name) ?? ""] }

    func validate() throws {
        let recordsEarlierVersion = earlierVersionID.flatMap { id in Int64(id).map { $0 > 0 && String($0) == id } } == true
        guard (version == 1 && earlierVersionID == nil || version == 2 && recordsEarlierVersion),
              account.count == 32, openedValidator.count == 32, openedDigest.count == 32, submittedDigest.count == 32,
              openedDigest != submittedDigest, WebDAVFolderIntent.validName(name), WebDAVFolderIntent.supportsParent(folder),
              [parentID, parentInstanceID, fileID, fileInstanceID].allSatisfy(WebDAVResource.validFileID),
              folder.allSatisfy({ $0.removingPercentEncoding.flatMap(WebDAVServer.wireSegment) == $0 }) else {
            throw WebDAVFailure.activityUnavailable
        }
    }

    func overlaps(_ other: Self) -> Bool {
        fileInstanceID == other.fileInstanceID
            || (folder == other.folder || parentInstanceID == other.parentInstanceID) && WebDAVFolderIntent.matchesName(name, other.name)
    }

    func matchesParent(_ parent: WebDAVResource) -> Bool {
        parent.isIdentifiedUnsharedFolder && parent.path == folder && parent.fileID == parentID && parent.instanceFileID == parentInstanceID
    }

    func matchesFile(_ file: WebDAVResource, on provider: WebDAVProvider) -> Bool {
        file.canReadOriginal(on: provider) && file.path == filePath && file.fileID == fileID && file.instanceFileID == fileInstanceID
    }

    static func digest(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
}

@_spi(ApplicationOwnership)
public struct WebDAVOriginalSaveReview: Identifiable, Sendable, CustomReflectable {
    let intent: WebDAVOriginalSaveIntent
    public var id: UUID { intent.id }
    public var isVersionRestore: Bool { intent.earlierVersionID != nil }
    public var displayName: String {
        let path = (intent.folder.compactMap(\.removingPercentEncoding) + [intent.name]).joined(separator: " / ")
        return isVersionRestore ? "Restore Earlier Version · " + path : path
    }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum WebDAVOriginalSaveOutcome: Sendable, Equatable {
    case saved, savedWithLocalRecord, noChanges, needsReview
}

@_spi(ApplicationOwnership)
public struct WebDAVOriginalSaveResult: Sendable {
    public let outcome: WebDAVOriginalSaveOutcome
    public let continuingDraft: WebDAVEditorDraft?
}

@_spi(ApplicationOwnership)
public enum WebDAVOriginalSaveState: Sendable, Equatable {
    case matchesDraft, matchesOpenedVersion, locked, changed, parentNotOpen
}

@_spi(ApplicationOwnership)
public struct WebDAVOriginalSaveHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<WebDAVOriginalSaveIntent>
    private static let nextcloudNamespace = PrivateProviderRecords.Namespace(leaf: "nextcloud-original-save-records",
        marker: ".traverse-nextcloud-original-saves-v1", markerBytes: Data("Traverse Nextcloud original saves v1\n".utf8))
    private static let ownCloudNamespace = PrivateProviderRecords.Namespace(leaf: "owncloud-original-save-records",
        marker: ".traverse-owncloud-original-saves-v1", markerBytes: Data("Traverse ownCloud original saves v1\n".utf8))
    private static let openCloudNamespace = PrivateProviderRecords.Namespace(leaf: "opencloud-original-save-records",
        marker: ".traverse-opencloud-original-saves-v1", markerBytes: Data("Traverse OpenCloud original saves v1\n".utf8))
    private let records: PrivateProviderIntents<WebDAVOriginalSaveIntent>
    let provider: WebDAVProvider

    public init(stateDirectory: URL) { self.init(stateDirectory: stateDirectory, provider: .nextcloud) }

    public static func ownCloudServer(stateDirectory: URL) -> Self { .init(stateDirectory: stateDirectory, provider: .ownCloudServer) }

    public static func openCloud(stateDirectory: URL) -> Self { .init(stateDirectory: stateDirectory, provider: .openCloud) }

    private init(stateDirectory: URL, provider: WebDAVProvider) {
        self.provider = provider
        let namespace = switch provider {
        case .ownCloudServer: Self.ownCloudNamespace
        case .openCloud: Self.openCloudNamespace
        default: Self.nextcloudNamespace
        }
        records = .init(stateDirectory: stateDirectory, namespace: namespace)
    }

    func add(_ intent: WebDAVOriginalSaveIntent) async throws -> Reservation {
        try await perform { try await records.add(intent) }
    }

    func pending(account: Data) async throws -> [WebDAVOriginalSaveReview] {
        try await perform { try await records.pending(account: account).map { .init(intent: $0) } }
    }

    func reserve(_ review: WebDAVOriginalSaveReview) async throws -> Reservation {
        try await perform { try await records.reserve(review.intent) }
    }

    func retire(_ reservation: Reservation) async throws {
        try await perform { try await records.retire(reservation) }
    }

    static func finish(_ reservation: Reservation, in history: Self) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(reservation); return true }
            catch { return false }
        }.value
    }

    private func perform<Value>(_ action: () async throws -> Value) async throws -> Value {
        do { return try await action() }
        catch PrivateProviderIntentFailure.overlapping { throw WebDAVFailure.originalSaveNeedsReview }
        catch let failure as WebDAVFailure { throw failure }
        catch is CancellationError { throw CancellationError() }
        catch { throw WebDAVFailure.activityUnavailable }
    }
}

struct WebDAVOriginalSave: Sendable {
    let client: WebDAVClient
    let intent: WebDAVOriginalSaveIntent
    let provider: WebDAVProvider
    private var readScope: WebDAVUnsharedExport { provider == .ownCloudServer ? .ownCloudServer : .classic }

    func perform(opened: WebDAVResource, edited: Data, history: WebDAVOriginalSaveHistory,
                 confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> (outcome: WebDAVOriginalSaveOutcome, unlockedFile: WebDAVResource?) {
        let ancestors = try await observeAncestors()
        guard !ancestors.contains(where: { $0.instanceFileID == intent.parentInstanceID }) else { throw WebDAVFailure.changed }
        try await checkOpened(opened, ancestors: ancestors)
        guard await current() else { throw WebDAVFailure.changed }
        let record = try await history.add(intent)
        let lockStart: ContinuousClock.Instant
        do {
            try await checkOpened(opened, ancestors: ancestors)
            guard await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            lockStart = .now
        } catch {
            guard await WebDAVOriginalSaveHistory.finish(record, in: history) else { return (.needsReview, nil) }
            throw error
        }

        // The record already exists if either server request has an uncertain result.
        // Keep the short lease token in this task only.
        guard let reply = try? await client.lockOriginal(opened, on: provider) else { return (.needsReview, nil) }
        if [412, 423].contains(reply.status), reply.lockToken == nil {
            guard await WebDAVOriginalSaveHistory.finish(record, in: history) else { return (.needsReview, nil) }
            throw reply.status == 423 ? WebDAVFailure.originalLocked : WebDAVFailure.changed
        }
        guard reply.status == 200, let token = reply.lockToken.flatMap(WebDAVWriteLockToken.init(_:)) else { return (.needsReview, nil) }

        var putAttempted = false
        var putAcknowledged = false
        let writtenTag: String?
        var refusal: (any Error)?
        do {
            let (file, deadline) = try await checkLease(token, opened: opened, started: lockStart, ancestors: ancestors)
            guard await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            guard ContinuousClock.now.advanced(by: .seconds(2)) < deadline else { throw WebDAVFailure.changed }
            putAttempted = true
            let result = try await client.replaceOriginal(file, using: token, bytes: edited, on: provider)
            putAcknowledged = true
            let observed = try await inspect()
            writtenTag = if result.status == 204, observed.lock.belongs(to: token),
                let tag = observed.file.etag, tag.isStrong, tag.value == result.etag,
                provider == .nextcloud || tag != opened.etag { tag.value } else { nil }
        } catch {
            writtenTag = nil
            refusal = error
        }

        // Stop still drains the exact known lease. Never release a token discovered
        // on somebody else's lock or repeat a potentially submitted PUT.
        // If a PUT answer was lost, allow the bounded lease to expire in case
        // that request is still being handled by the server.
        guard !putAttempted || putAcknowledged else { return (.needsReview, nil) }
        let released = await Task.detached(priority: .utility) {
            await releaseIfOwned(token)
        }.value
        guard released else { return (.needsReview, nil) }
        if let refusal, !putAttempted {
            guard await WebDAVOriginalSaveHistory.finish(record, in: history) else { return (.needsReview, nil) }
            throw refusal
        }
        // Independently check the released original even when the locked ETag was stable.
        guard let writtenTag, let final = try? await checkUnlockedVersion(), final.state == .matchesDraft,
              provider == .nextcloud || final.file?.etag?.value == writtenTag else { return (.needsReview, nil) }
        guard await WebDAVOriginalSaveHistory.finish(record, in: history) else { return (.savedWithLocalRecord, nil) }
        return (.saved, final.file)
    }

    func checkCurrent() async throws -> WebDAVOriginalSaveState {
        try await checkUnlockedVersion().state
    }

    private func checkUnlockedVersion() async throws -> (state: WebDAVOriginalSaveState, file: WebDAVResource?) {
        let ancestors = provider == .ownCloudServer ? try await observeAncestors() : []
        try await checkParent(ancestors: ancestors)
        let current: WebDAVOriginalObservation
        do { current = try await inspect() }
        catch WebDAVFailure.changed { return (.changed, nil) }
        catch WebDAVFailure.originalSaveUnavailable { return (.changed, nil) }
        guard current.lock == .unlocked else { return (.locked, nil) }
        let body = try await client.readFile(current.file, upTo: WebDAVSession.maximumTextBytes, unsharedExport: readScope)
        let final = try await inspect()
        guard current.file.matchesFileVersion(final.file) else { return (.changed, nil) }
        guard final.lock == .unlocked else { return (.locked, nil) }
        try await checkParent(ancestors: ancestors)
        let digest = WebDAVOriginalSaveIntent.digest(body)
        if digest == intent.submittedDigest { return (.matchesDraft, final.file) }
        if digest == intent.openedDigest { return (.matchesOpenedVersion, nil) }
        return (.changed, nil)
    }

    private func observeAncestors() async throws -> [WebDAVResource] {
        guard provider == .ownCloudServer else { return try await client.folderCreationAncestors(of: intent.folder) }
        var ancestors: [WebDAVResource] = [], identities: Set<String> = []
        for depth in 0..<intent.folder.count {
            let next = try await ownedFolder(Array(intent.folder.prefix(depth)))
            guard let id = next.instanceFileID, identities.insert(id).inserted else { throw WebDAVFailure.changed }
            ancestors.append(next)
        }
        return ancestors
    }

    private func ownedFolder(_ path: [String]) async throws -> WebDAVResource {
        guard let folder = try await client.inspectOwnedClassicResource(path, folder: true, on: provider) else {
            throw WebDAVFailure.changed
        }
        return folder
    }

    private func checkParent(ancestors: [WebDAVResource] = []) async throws {
        if provider == .ownCloudServer {
            for expected in ancestors {
                guard try expected.matchesFolder(await ownedFolder(expected.path)) else { throw WebDAVFailure.changed }
            }
            guard try intent.matchesParent(await ownedFolder(intent.folder)) else { throw WebDAVFailure.changed }
        } else {
            try await client.recheckFolderCreationAncestors(ancestors)
            guard try intent.matchesParent(await client.inspect(intent.folder, collection: true)) else { throw WebDAVFailure.changed }
        }
    }

    private func inspect() async throws -> WebDAVOriginalObservation {
        let item = try await client.inspectOriginal(intent.filePath, on: provider)
        guard intent.matchesFile(item.file, on: provider) else { throw WebDAVFailure.changed }
        return item
    }

    private func checkOpened(_ opened: WebDAVResource, ancestors: [WebDAVResource]) async throws {
        try await checkParent(ancestors: ancestors)
        let first = try await inspect()
        guard first.lock == .unlocked else { throw WebDAVFailure.originalLocked }
        guard first.file.canUpdateOriginal(on: provider), opened.matchesFileVersion(first.file) else { throw WebDAVFailure.changed }
        try await checkOriginalBytes(first.file)
        let final = try await inspect()
        guard final.lock == .unlocked else { throw WebDAVFailure.originalLocked }
        guard final.file.canUpdateOriginal(on: provider), opened.matchesFileVersion(final.file) else { throw WebDAVFailure.changed }
    }

    private func checkOriginalBytes(_ observed: WebDAVResource) async throws {
        let data = try await client.readFile(observed, upTo: WebDAVSession.maximumTextBytes, unsharedExport: readScope)
        guard WebDAVOriginalSaveIntent.digest(data) == intent.openedDigest else { throw WebDAVFailure.changed }
    }

    private func checkLease(_ token: WebDAVWriteLockToken, opened: WebDAVResource, started: ContinuousClock.Instant,
                            ancestors: [WebDAVResource]) async throws -> (WebDAVResource, ContinuousClock.Instant) {
        let took = try await inspect()
        guard case .token(let observed, let seconds?) = took.lock, observed == token, took.file.canUpdateOriginal(on: provider),
              provider == .nextcloud || opened.matchesFileVersion(took.file) else {
            throw WebDAVFailure.originalSaveUnavailable
        }
        let deadline = started.advanced(by: .seconds(seconds))
        try await checkOriginalBytes(took.file)
        try await checkParent(ancestors: ancestors)
        let final = try await inspect()
        guard case .token(let observed, let remaining?) = final.lock, observed == token, remaining > 2,
              took.file.matchesFileVersion(final.file), final.file.canUpdateOriginal(on: provider),
              ContinuousClock.now.advanced(by: .seconds(2)) < deadline else { throw WebDAVFailure.changed }
        return (final.file, deadline)
    }

    private func releaseIfOwned(_ token: WebDAVWriteLockToken) async -> Bool {
        do {
            try await checkParent()
            guard try await inspect().lock.belongs(to: token), try await client.unlockOriginal(intent.filePath, using: token),
                  try await inspect().lock == .unlocked else { return false }
            try await checkParent()
            return true
        } catch { return false }
    }
}
