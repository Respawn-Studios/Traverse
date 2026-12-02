import CryptoKit
import Foundation

@_spi(ApplicationOwnership)
public enum NextcloudVersionLabelOutcome: Sendable, Equatable {
    case verified, verifiedWithLocalRecord, changed, needsReview, notSubmittedWithLocalRecord
}

@_spi(ApplicationOwnership)
public enum NextcloudVersionLabelReviewState: Sendable, Equatable {
    case matchingLabel, differentLabel, originalUnavailable, openOriginalFolder
}

struct NextcloudVersionLabelIntent: PrivateProviderIntent {
    static let maximumBytes = 8_192
    let formatVersion: Int
    let id: UUID
    let account: Data
    let folder: [String]
    let parentID: String
    let parentInstance: String
    let name: String
    let fileID: String
    let instance: String
    let revision: String
    let revisionTag: String
    let byteCount: Int64
    let before: Data?
    let after: Data

    var recordName: String { "label-" + id.uuidString + ".json" }
    var timestamp: Date { Date(timeIntervalSince1970: TimeInterval(Int64(revision) ?? 0)) }

    func validate() throws {
        guard formatVersion == 1, account.count == 32, WebDAVFolderIntent.supportsParent(folder),
              folder.allSatisfy({ segment in
                  segment.removingPercentEncoding.flatMap(WebDAVServer.wireSegment) == segment
              }), WebDAVFolderIntent.validName(name),
              [parentID, parentInstance, fileID, instance].allSatisfy(WebDAVResource.validFileID),
              let numericID = UInt64(fileID), numericID > 0, fileID == String(numericID),
              let number = Int64(revision), (1...253_402_300_799).contains(number), revision == String(number),
              revisionTag == revision || revisionTag == "\"\(revision)\"", byteCount >= 0,
              before.map({ $0.count == 32 }) != false, after.count == 32, before != after
        else { throw WebDAVFailure.activityUnavailable }
    }

    func overlaps(_ other: Self) -> Bool { fileID == other.fileID && instance == other.instance && revision == other.revision }

    func matchesParent(_ resource: WebDAVResource) -> Bool {
        resource.isIdentifiedUnsharedFolder && resource.path == folder
            && resource.fileID == parentID && resource.instanceFileID == parentInstance
    }

    func matchesOriginal(_ resource: WebDAVResource) -> Bool {
        resource.canBrowseVersions(on: .nextcloud) && resource.canExportUnsharedFile
            && resource.fileID == fileID && resource.instanceFileID == instance
            && resource.path.dropLast().elementsEqual(folder)
            && resource.path.last?.removingPercentEncoding?.utf8.elementsEqual(name.utf8) == true
    }

    func matchesVersion(_ offered: WebDAVVersion) -> Bool {
        offered.id == revision && offered.etag == revisionTag && offered.byteCount == byteCount
    }

    static func digest(_ label: String) -> Data { Data(SHA256.hash(data: Data(label.utf8))) }
}

@_spi(ApplicationOwnership)
public struct NextcloudVersionLabelReview: Identifiable, Sendable, CustomReflectable {
    let intent: NextcloudVersionLabelIntent
    public var id: UUID { intent.id }
    public var displayName: String {
        intent.name + " · " + intent.timestamp.formatted(date: .abbreviated, time: .shortened)
    }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct NextcloudVersionLabelHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<NextcloudVersionLabelIntent>
    private static let namespace = PrivateProviderRecords.Namespace(leaf: "nextcloud-version-label-activity",
        marker: ".traverse-nextcloud-version-label-v1", markerBytes: Data("Traverse Nextcloud version label records v1\n".utf8))
    private let records: PrivateProviderIntents<NextcloudVersionLabelIntent>

    public init(stateDirectory: URL) { records = .init(stateDirectory: stateDirectory, namespace: Self.namespace) }

    public static func acceptsLabel(_ label: String) -> Bool {
        (1...96).contains(label.utf8.count) && label == label.trimmingCharacters(in: .whitespacesAndNewlines)
            && !label.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) || CharacterSet.illegalCharacters.contains($0)
            }
    }

    func add(_ intent: NextcloudVersionLabelIntent) async throws -> Reservation { try await perform { try await records.add(intent) } }
    func pending(account: Data) async throws -> [NextcloudVersionLabelReview] {
        try await perform { try await records.pending(account: account).map { .init(intent: $0) } }
    }
    func reserve(_ item: NextcloudVersionLabelReview) async throws -> Reservation {
        try await perform { try await records.reserve(item.intent) }
    }
    func retire(_ reservation: Reservation) async throws { try await perform { try await records.retire(reservation) } }

    private func perform<Value>(_ work: () async throws -> Value) async throws -> Value {
        do { return try await work() }
        catch PrivateProviderIntentFailure.overlapping { throw WebDAVFailure.versionLabelNeedsReview }
        catch is CancellationError { throw CancellationError() }
        catch { throw WebDAVFailure.activityUnavailable }
    }
}
