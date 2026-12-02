import CryptoKit
import ExplorerCore
import Foundation

struct WebDAVFileRenameIntent: PrivateProviderIntent {
    static let maximumBytes = 16_384

    struct Parent: Codable, Equatable, Sendable {
        let path: [String]
        let id: String
        let instanceID: String

        var isValid: Bool {
            WebDAVFolderIntent.supportsParent(path) && WebDAVResource.validFileID(id) && WebDAVResource.validFileID(instanceID)
                && path.allSatisfy { $0.removingPercentEncoding.flatMap(WebDAVServer.wireSegment) == $0 }
        }

        func matches(_ folder: WebDAVResource) -> Bool {
            folder.isIdentifiedUnsharedFolder && folder.path == path && folder.fileID == id && folder.instanceFileID == instanceID
        }
    }
    let version: Int
    let id: UUID
    let account: Data
    let path: [String]
    let parentID: String
    let parentInstanceID: String
    let fileID: String
    let fileInstanceID: String
    let previous: String
    let proposed: String
    let byteCount: Int64
    let validator: Data
    var receivingParent: Parent? = nil

    var originalParent: Parent { .init(path: path, id: parentID, instanceID: parentInstanceID) }
    var targetParent: Parent { receivingParent ?? originalParent }
    var isMove: Bool { version == 2 }

    func involves(_ folder: [String]) -> Bool { path == folder || targetParent.path == folder }

    var recordName: String { "rename-" + id.uuidString + ".json" }

    func validate() throws {
        guard account.count == 32, validator.count == 32, byteCount >= 0, originalParent.isValid,
              [fileID, fileInstanceID].allSatisfy(WebDAVResource.validFileID), WebDAVFolderIntent.validName(previous) else {
            throw WebDAVFailure.activityUnavailable
        }
        if isMove, let receivingParent, receivingParent.isValid, receivingParent.path != path,
           receivingParent.id != parentID, receivingParent.instanceID != parentInstanceID,
           proposed.utf8.elementsEqual(previous.utf8) { return }
        guard version == 1, receivingParent == nil, WebDAVSession.acceptsUnusedSiblingName(proposed, differingFrom: previous) else {
            throw WebDAVFailure.activityUnavailable
        }
    }

    func overlaps(_ other: Self) -> Bool {
        if fileInstanceID == other.fileInstanceID { return true }
        let slots = [(originalParent, previous), (targetParent, proposed)]
        let otherSlots = [(other.originalParent, other.previous), (other.targetParent, other.proposed)]
        return slots.contains { parent, name in
            otherSlots.contains { candidate, spelling in
                (parent.path == candidate.path || parent.id == candidate.id && parent.instanceID == candidate.instanceID)
                    && WebDAVFolderIntent.matchesName(name, spelling)
            }
        }
    }

    func matchesParent(_ folder: WebDAVResource) -> Bool {
        originalParent.matches(folder)
    }

    func matchesOrigin(_ file: WebDAVResource, on provider: WebDAVProvider = .nextcloud) -> Bool {
        matchesFile(file, named: previous, in: originalParent, on: provider)
    }
    func matchesTarget(_ file: WebDAVResource, on provider: WebDAVProvider = .nextcloud) -> Bool {
        matchesFile(file, named: proposed, in: targetParent, on: provider)
    }

    private func matchesFile(_ file: WebDAVResource, named name: String, in parent: Parent, on provider: WebDAVProvider) -> Bool {
        let tag = file.etag
        return file.identifiesUnsharedFile(on: provider) && file.fileID == fileID && file.instanceFileID == fileInstanceID
            && WebDAVServer.wireSegment(name).map { file.path == parent.path + [$0] } == true
            && file.byteCount == byteCount && tag.map { $0.isStrong && Self.digest($0) == validator } == true
    }

    static func digest(_ tag: WebDAVETag) -> Data { Data(SHA256.hash(data: Data(tag.value.utf8))) }
}

@_spi(ApplicationOwnership)
public struct WebDAVFileRenameReview: Identifiable, Sendable, CustomReflectable {
    let intent: WebDAVFileRenameIntent
    public var id: UUID { intent.id }
    public var isMove: Bool { intent.isMove }
    public var displayName: String {
        let folder = intent.path.compactMap(\.removingPercentEncoding)
        if isMove {
            let target = intent.targetParent.path.compactMap(\.removingPercentEncoding)
            return (folder + [intent.previous]).joined(separator: " / ") + " → " + (target + [intent.proposed]).joined(separator: " / ")
        }
        return (folder + [intent.previous + " → " + intent.proposed]).joined(separator: " / ")
    }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum WebDAVFileRenameState: Sendable, Equatable {
    case originalVisible, newNameVisible, changed, parentNotOpen
}

@_spi(ApplicationOwnership)
public enum WebDAVFileRenameOutcome: Sendable, Equatable {
    case renamed, renamedWithLocalRecord, stoppedWithLocalRecord, needsReview
}

@_spi(ApplicationOwnership)
public struct WebDAVFileRenameHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<WebDAVFileRenameIntent>
    private static let nextcloud = PrivateProviderRecords.Namespace(leaf: "nextcloud-file-rename-records",
        marker: ".traverse-nextcloud-file-renames-v1", markerBytes: Data("Traverse Nextcloud file renames v1\n".utf8))
    private static let ownCloudServer = PrivateProviderRecords.Namespace(leaf: "owncloud-file-rename-records",
        marker: ".traverse-owncloud-file-renames-v1", markerBytes: Data("Traverse ownCloud file renames v1\n".utf8))
    let provider: WebDAVProvider
    private let records: PrivateProviderIntents<WebDAVFileRenameIntent>

    public init(stateDirectory: URL) {
        self.init(stateDirectory: stateDirectory, provider: .nextcloud, namespace: Self.nextcloud)
    }

    public static func ownCloudServer(stateDirectory: URL) -> Self {
        .init(stateDirectory: stateDirectory, provider: .ownCloudServer, namespace: Self.ownCloudServer)
    }

    private init(stateDirectory: URL, provider: WebDAVProvider, namespace: PrivateProviderRecords.Namespace) {
        self.provider = provider
        records = .init(stateDirectory: stateDirectory, namespace: namespace)
    }

    func add(_ intent: WebDAVFileRenameIntent) async throws -> Reservation { try await perform { try await records.add(intent) } }
    func pending(account: Data) async throws -> [WebDAVFileRenameReview] {
        try await perform { try await records.pending(account: account).map { .init(intent: $0) } }
    }
    func reserve(_ review: WebDAVFileRenameReview) async throws -> Reservation {
        try await perform { try await records.reserve(review.intent) }
    }
    func retire(_ reservation: Reservation) async throws { try await perform { try await records.retire(reservation) } }

    private func perform<Value>(_ action: () async throws -> Value) async throws -> Value {
        do { return try await action() }
        catch PrivateProviderIntentFailure.overlapping { throw WebDAVFailure.renameNeedsReview }
        catch let failure as WebDAVFailure { throw failure }
        catch is CancellationError { throw CancellationError() }
        catch { throw WebDAVFailure.activityUnavailable }
    }
}
