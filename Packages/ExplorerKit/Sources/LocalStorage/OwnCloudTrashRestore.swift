import CryptoKit
import ExplorerCore
import Foundation

struct OwnCloudTrashFile: Equatable, Sendable {
    let leaf: String
    let name: String
    let encodedName: String
    let parent: [String]
    let bytes: Int64
    let date: Date
    let tag: WebDAVETag

    var destination: [String] { parent + [encodedName] }

    init?(leaf: String, name: String, originalLocation: String?, bytes: Int64?, date: Date, tag: WebDAVETag?) {
        guard Self.validLeaf(leaf), WebDAVFolderIntent.validName(name), let encodedName = WebDAVServer.wireSegment(name),
              let originalLocation, let bytes, bytes >= 0, let tag, tag.isStrong else { return nil }
        let relative = originalLocation.hasPrefix("/") ? originalLocation.dropFirst() : originalLocation[...]
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard let original = components.last, original.utf8.elementsEqual(name.utf8) else { return nil }
        let parent = components.dropLast().compactMap { WebDAVServer.wireSegment(String($0)) }
        guard parent.count == components.count - 1, WebDAVFolderIntent.supportsParent(parent) else { return nil }
        self.leaf = leaf
        self.name = name
        self.encodedName = encodedName
        self.parent = parent
        self.bytes = bytes
        self.date = date
        self.tag = tag
    }

    static func validLeaf(_ leaf: String) -> Bool {
        guard let rawID = UInt64(leaf), rawID > 0 else { return false }
        return leaf == String(rawID)
    }
}

enum OwnCloudTrashRestoreWork {
    static func restore(_ selected: OwnCloudTrashFile, using client: WebDAVClient, account: Data,
        history: OwnCloudTrashRestoreHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> OwnCloudTrashRestoreOutcome {
        guard await current() else { throw WebDAVFailure.changed }
        let ancestors = try await client.folderCreationAncestors(of: selected.parent)
        let parent = try await client.inspect(selected.parent, collection: true)
        let intent = try OwnCloudTrashRestoreIntent(account: account, trash: selected, parent: parent)
        func checkAdmission() async throws {
            let trash = try await client.listOwnCloudTrash()
            guard !trash.isIncomplete, trash.rows.compactMap(\.ownCloudRestore).contains(where: intent.matchesSource) else {
                throw WebDAVFailure.changed
            }
            try await client.recheckFolderCreationAncestors(ancestors)
            guard try await client.inspectIfPresent(selected.destination) == nil else { throw WebDAVFailure.nameInUse }
            let parent = try await client.inspect(selected.parent, collection: true)
            guard intent.matchesParent(parent), parent.canCreateChildFile else { throw WebDAVFailure.changed }
            guard await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
        }
        try await checkAdmission()
        let held = try await history.add(intent)
        do { try await checkAdmission() }
        catch {
            guard await retire(held, in: history) else { return .stoppedWithLocalRecord }
            throw error
        }

        let reply: WebDAVHTTPResponse
        do { reply = try await client.restoreOwnCloudTrashFile(selected) }
        catch { return .needsReview }
        if reply.status == 412 {
            let evidence = try? await proof(intent, using: client)
            guard evidence?.state == .stillInTrash else { return .needsReview }
            guard await retire(held, in: history) else { return .stoppedWithLocalRecord }
            throw evidence?.target == nil ? WebDAVFailure.changed : .nameInUse
        }
        guard [201, 204].contains(reply.status),
              let checked = try? await proof(intent, using: client), checked.state == .restored,
              reply.createdFileID.map({ $0 == checked.target?.instanceFileID }) != false else { return .needsReview }
        return await retire(held, in: history) ? .restored : .restoredWithLocalRecord
    }

    static func proof(_ intent: OwnCloudTrashRestoreIntent, using client: WebDAVClient) async throws
        -> (state: OwnCloudTrashRestoreState, target: WebDAVResource?) {
        guard let destination = intent.destination else { throw WebDAVFailure.activityUnavailable }
        let ancestors = try await client.folderCreationAncestors(of: intent.parent)
        let parent = try await client.inspect(intent.parent, collection: true)
        guard intent.matchesParent(parent) else { return (.changed, nil) }
        let target = try await client.inspectIfPresent(destination)
        let trash = try await client.listOwnCloudTrash()
        guard !trash.isIncomplete else { return (.changed, target) }
        let afterParent = try await client.inspect(intent.parent, collection: true)
        try await client.recheckFolderCreationAncestors(ancestors)
        guard intent.matchesParent(afterParent) else { return (.changed, target) }
        if trash.rows.contains(where: { $0.leaf == intent.leaf }) {
            let matches = trash.rows.compactMap(\.ownCloudRestore).contains(where: intent.matchesSource)
            return (matches ? .stillInTrash : .changed, target)
        }
        guard let target, intent.matchesOutput(target), let confirmed = try await client.inspectIfPresent(destination),
              target.matchesFileVersion(confirmed, binding: .fileID), intent.matchesOutput(confirmed) else { return (.changed, target) }
        return (.restored, confirmed)
    }

    static func retire(_ held: OwnCloudTrashRestoreHistory.Reservation, in history: OwnCloudTrashRestoreHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(held); return true }
            catch { return false }
        }.value
    }
}

struct OwnCloudTrashRestoreIntent: PrivateProviderIntent {
    static let maximumBytes = 16_384
    let version: Int
    let id: UUID
    let account: Data
    let leaf: String
    let name: String
    let parent: [String]
    let parentID: String
    let parentInstanceID: String
    let date: Date
    let bytes: Int64
    let validator: Data

    var recordName: String { "restore-" + id.uuidString + ".json" }
    var destination: [String]? { WebDAVServer.wireSegment(name).map { parent + [$0] } }

    init(account: Data, trash: OwnCloudTrashFile, parent: WebDAVResource) throws {
        guard parent.path == trash.parent, parent.isIdentifiedUnsharedFolder, parent.canCreateChildFile,
              let id = parent.fileID, let instance = parent.instanceFileID else { throw WebDAVFailure.changed }
        self.version = 1
        self.id = UUID()
        self.account = account
        leaf = trash.leaf
        name = trash.name
        self.parent = trash.parent
        parentID = id
        parentInstanceID = instance
        date = trash.date
        bytes = trash.bytes
        validator = Self.digest(trash.tag)
    }

    func validate() throws {
        guard version == 1, account.count == 32, validator.count == 32, bytes >= 0,
              OwnCloudTrashFile.validLeaf(leaf), destination != nil, WebDAVFolderIntent.validName(name),
              WebDAVFolderIntent.supportsParent(parent), parent.allSatisfy({ $0.removingPercentEncoding.flatMap(WebDAVServer.wireSegment) == $0 }),
              WebDAVResource.validFileID(parentID), WebDAVResource.validFileID(parentInstanceID) else {
            throw WebDAVFailure.activityUnavailable
        }
    }

    func overlaps(_ other: Self) -> Bool {
        leaf == other.leaf || (parent == other.parent || parentID == other.parentID && parentInstanceID == other.parentInstanceID)
            && WebDAVFolderIntent.matchesName(name, other.name)
    }

    func matchesParent(_ resource: WebDAVResource) -> Bool {
        resource.path == parent && resource.isIdentifiedUnsharedFolder
            && resource.fileID == parentID && resource.instanceFileID == parentInstanceID
    }

    func matchesSource(_ file: OwnCloudTrashFile) -> Bool {
        file.leaf == leaf && file.parent == parent && file.name.utf8.elementsEqual(name.utf8)
            && file.date == date && file.bytes == bytes && Self.digest(file.tag) == validator
    }

    func matchesOutput(_ resource: WebDAVResource) -> Bool {
        resource.canExportUnsharedFile && resource.path == destination && resource.fileID == leaf && resource.byteCount == bytes
            && resource.etag.map { $0.isStrong && Self.digest($0) == validator } == true
    }

    static func digest(_ tag: WebDAVETag) -> Data { Data(SHA256.hash(data: Data(tag.value.utf8))) }
}

@_spi(ApplicationOwnership) public struct OwnCloudTrashRestoreReview: Identifiable, Sendable, CustomReflectable {
    let intent: OwnCloudTrashRestoreIntent
    public var id: UUID { intent.id }
    public var displayName: String { (intent.parent.compactMap(\.removingPercentEncoding) + [intent.name]).joined(separator: " / ") }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership) public enum OwnCloudTrashRestoreState: Sendable, Equatable {
    case restored, stillInTrash, changed
}

@_spi(ApplicationOwnership) public enum OwnCloudTrashRestoreOutcome: Sendable, Equatable {
    case restored, restoredWithLocalRecord, stoppedWithLocalRecord, needsReview
}

@_spi(ApplicationOwnership) public struct OwnCloudTrashRestoreHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<OwnCloudTrashRestoreIntent>
    private static let namespace = PrivateProviderRecords.Namespace(leaf: "owncloud-trash-restore-records",
        marker: ".traverse-owncloud-trash-restore-v1", markerBytes: Data("Traverse ownCloud Trash restore v1\n".utf8))
    private let records: PrivateProviderIntents<OwnCloudTrashRestoreIntent>

    public init(stateDirectory: URL) { records = .init(stateDirectory: stateDirectory, namespace: Self.namespace) }

    func add(_ intent: OwnCloudTrashRestoreIntent) async throws -> Reservation { try await perform { try await records.add(intent) } }
    func pending(account: Data) async throws -> [OwnCloudTrashRestoreReview] {
        try await perform { try await records.pending(account: account).map { .init(intent: $0) } }
    }
    func reserve(_ review: OwnCloudTrashRestoreReview) async throws -> Reservation { try await perform { try await records.reserve(review.intent) } }
    func retire(_ reservation: Reservation) async throws { try await perform { try await records.retire(reservation) } }

    private func perform<Value>(_ action: () async throws -> Value) async throws -> Value {
        do { return try await action() }
        catch let failure as WebDAVFailure { throw failure }
        catch is CancellationError { throw CancellationError() }
        catch { throw WebDAVFailure.activityUnavailable }
    }
}
