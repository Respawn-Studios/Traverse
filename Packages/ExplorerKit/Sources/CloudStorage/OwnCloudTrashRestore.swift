import CryptoKit
import ExplorerCore
import Foundation

struct OwnCloudTrashFile: Equatable, Sendable {
    let leaf: String
    let name: String
    let parent: [String]
    let bytes: Int64
    let date: Date
    let tag: WebDAVETag

    init?(leaf: String, name: String, originalLocation: String?, bytes: Int64?, date: Date, tag: WebDAVETag?) {
        guard Self.validLeaf(leaf), WebDAVFolderIntent.validName(name),
              let originalLocation, let bytes, bytes >= 0, let tag, tag.isStrong else { return nil }
        let relative = originalLocation.hasPrefix("/") ? originalLocation.dropFirst() : originalLocation[...]
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard let original = components.last, original.utf8.elementsEqual(name.utf8) else { return nil }
        let parent = components.dropLast().compactMap { WebDAVServer.wireSegment(String($0)) }
        guard parent.count == components.count - 1, WebDAVFolderIntent.supportsParent(parent) else { return nil }
        self.leaf = leaf
        self.name = name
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

@_spi(ApplicationOwnership) public struct OwnCloudTrashRestoreOffer: Sendable, CustomReflectable {
    let pageID: UUID
    let account: Data
    let source: OwnCloudTrashFile
    let parent: WebDAVResource
    let ancestors: [WebDAVResource]

    public var folderName: String {
        let components = parent.path.compactMap(\.removingPercentEncoding)
        return components.isEmpty ? "Files" : components.joined(separator: " › ")
    }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

enum OwnCloudTrashRestoreWork {
    static func observe(_ selected: OwnCloudTrashFile, pageID: UUID, using client: WebDAVClient, account: Data,
        confirming current: @MainActor @Sendable () -> Bool) async throws -> OwnCloudTrashRestoreOffer {
        guard await current() else { throw WebDAVFailure.changed }
        let trash = try await client.listOwnCloudTrash()
        guard !trash.isIncomplete, trash.rows.compactMap(\.ownCloudRestore).contains(selected) else {
            throw WebDAVFailure.changed
        }
        let ancestors = try await client.folderCreationAncestors(of: selected.parent)
        let parent = try await client.inspect(selected.parent, collection: true)
        guard parent.path == selected.parent, parent.canCreateChildFile,
              !ancestors.contains(where: { $0.fileID == parent.fileID || $0.instanceFileID == parent.instanceFileID }),
              await current() else { throw WebDAVFailure.changed }
        return .init(pageID: pageID, account: account, source: selected, parent: parent, ancestors: ancestors)
    }

    static func restore(_ selected: OwnCloudTrashFile, using client: WebDAVClient, account: Data,
        history: OwnCloudTrashRestoreHistory, alternate: (name: String, offer: OwnCloudTrashRestoreOffer)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OwnCloudTrashRestoreOutcome {
        guard await current() else { throw WebDAVFailure.changed }
        let ancestors: [WebDAVResource]
        let parent: WebDAVResource
        if let alternate {
            ancestors = alternate.offer.ancestors
            parent = alternate.offer.parent
        } else {
            ancestors = try await client.folderCreationAncestors(of: selected.parent)
            parent = try await client.inspect(selected.parent, collection: true)
        }
        let intent = try OwnCloudTrashRestoreIntent(account: account, trash: selected, parent: parent, destinationName: alternate?.name)
        guard let destination = intent.destination else { throw WebDAVFailure.changed }
        func checkAdmission() async throws {
            let trash = try await client.listOwnCloudTrash()
            guard !trash.isIncomplete, trash.rows.compactMap(\.ownCloudRestore).contains(where: intent.matchesSource) else {
                throw WebDAVFailure.changed
            }
            try await client.recheckFolderCreationAncestors(ancestors)
            guard try await client.inspectIfPresent(destination) == nil else { throw WebDAVFailure.nameInUse }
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
        do { reply = try await client.restoreOwnCloudTrashFile(selected, to: destination) }
        catch { return .needsReview }
        let reviewedAncestors = alternate?.offer.ancestors
        if reply.status == 412 {
            let evidence = try? await proof(intent, using: client, expecting: reviewedAncestors)
            guard evidence?.state == .stillInTrash else { return .needsReview }
            guard await retire(held, in: history) else { return .stoppedWithLocalRecord }
            throw evidence?.target == nil ? WebDAVFailure.changed : .nameInUse
        }
        guard [201, 204].contains(reply.status),
              let checked = try? await proof(intent, using: client, expecting: reviewedAncestors), checked.state == .restored,
              reply.createdFileID.map({ $0 == checked.target?.instanceFileID }) != false else { return .needsReview }
        return await retire(held, in: history) ? .restored : .restoredWithLocalRecord
    }

    static func proof(_ intent: OwnCloudTrashRestoreIntent, using client: WebDAVClient, expecting reviewedAncestors: [WebDAVResource]? = nil) async throws
        -> (state: OwnCloudTrashRestoreState, target: WebDAVResource?) {
        guard let destination = intent.destination else { throw WebDAVFailure.activityUnavailable }
        let ancestors = try await client.folderCreationAncestors(of: intent.parent)
        let parent = try await client.inspect(intent.parent, collection: true)
        guard intent.matchesParent(parent) else { return (.changed, nil) }
        if intent.destinationName != nil {
            guard reviewedAncestors?.elementsEqual(ancestors, by: { $0.matchesFolder($1) }) != false,
                  !ancestors.contains(where: { $0.fileID == parent.fileID || $0.instanceFileID == parent.instanceFileID })
            else { return (.changed, nil) }
        }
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
        if intent.destinationName != nil {
            try await client.recheckFolderCreationAncestors(ancestors)
            let finalParent = try await client.inspect(intent.parent, collection: true)
            guard intent.matchesParent(finalParent) else { return (.changed, confirmed) }
        }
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
    let destinationName: String?
    let parent: [String]
    let parentID: String
    let parentInstanceID: String
    let date: Date
    let bytes: Int64
    let validator: Data

    var recordName: String { "restore-" + id.uuidString + ".json" }
    var targetName: String { destinationName ?? name }
    var destination: [String]? { WebDAVServer.wireSegment(targetName).map { parent + [$0] } }

    init(account: Data, trash: OwnCloudTrashFile, parent: WebDAVResource, destinationName: String?) throws {
        guard parent.path == trash.parent, parent.isIdentifiedUnsharedFolder, parent.canCreateChildFile,
              let id = parent.fileID, let instance = parent.instanceFileID else { throw WebDAVFailure.changed }
        self.version = destinationName == nil ? 1 : 2
        self.destinationName = destinationName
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
        let expectedVersion = destinationName == nil ? 1 : 2
        let validDestination = destinationName.map { WebDAVSession.acceptsUnusedSiblingName($0, differingFrom: name) } ?? true
        guard version == expectedVersion, validDestination, account.count == 32, validator.count == 32, bytes >= 0,
              OwnCloudTrashFile.validLeaf(leaf), destination != nil, WebDAVFolderIntent.validName(name),
              WebDAVFolderIntent.supportsParent(parent), parent.allSatisfy({ $0.removingPercentEncoding.flatMap(WebDAVServer.wireSegment) == $0 }),
              WebDAVResource.validFileID(parentID), WebDAVResource.validFileID(parentInstanceID) else {
            throw WebDAVFailure.activityUnavailable
        }
    }

    func overlaps(_ other: Self) -> Bool {
        leaf == other.leaf || (parent == other.parent || parentID == other.parentID && parentInstanceID == other.parentInstanceID)
            && WebDAVFolderIntent.matchesName(targetName, other.targetName)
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
    public var displayName: String { (intent.parent.compactMap(\.removingPercentEncoding) + [intent.targetName]).joined(separator: " / ") }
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
    private let journal: ProviderIntentJournal<OwnCloudTrashRestoreIntent, WebDAVFailure>

    public init(stateDirectory: URL) {
        journal = .init(stateDirectory: stateDirectory, namespace: Self.namespace,
            overlapping: .activityUnavailable, unavailable: .activityUnavailable)
    }

    func add(_ intent: OwnCloudTrashRestoreIntent) async throws -> Reservation { try await journal.add(intent) }
    func pending(account: Data) async throws -> [OwnCloudTrashRestoreReview] {
        try await journal.pending(account: account, allowingMissingState: false).map { .init(intent: $0) }
    }
    func reserve(_ review: OwnCloudTrashRestoreReview) async throws -> Reservation { try await journal.reserve(review.intent) }
    func retire(_ reservation: Reservation) async throws { try await journal.retire(reservation) }
}
