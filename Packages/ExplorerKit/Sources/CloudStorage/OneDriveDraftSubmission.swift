import Darwin
import FileOperations
import Foundation

/// A local receipt can authorize at most one final content PUT. The ready
/// name moves to the submitted name before the caller can send any bytes.
enum OneDriveDraftSubmission {
    typealias Reservation = ProviderRecordReservation<OneDrivePublicationIntent>
    private static let directoryName = "draft-replacement-submissions"
    private static let ownerName = ".traverse-onedrive-draft-submissions"
    private static let ownerMarker = Data("Traverse OneDrive draft submissions v1\n".utf8)
    private static let maximumRecords = 32

    private enum Phase: String, CaseIterable {
        case reserved = "reserved-"
        case ready = "ready-"
        case submitted = "submitted-"

        func name(for id: UUID) -> String { rawValue + id.uuidString }
    }

    private struct Marker: Codable, Equatable, Sendable {
        let version: Int
        let intent: OneDrivePublicationIntent
        let receipt: EntrySnapshot

        init(_ reservation: Reservation) {
            version = 1
            intent = reservation.intent
            receipt = reservation.identity
        }

        func matches(_ reservation: Reservation) -> Bool {
            intent == reservation.intent && receipt.sameObject(as: reservation.identity)
        }
    }

    static func reserve(_ primary: Reservation, in receipts: DirectoryAnchor) throws {
        guard primary.intent.draftReplacement != nil,
              let directory = try open(beside: receipts, creating: true) else { throw OneDriveFailure.activityUnavailable }
        try removeOrphans(in: directory, receipts: receipts)
        let names = try OperationJournal.privateDirectoryEntries(in: directory, limit: 66)
        guard names.filter({ $0 != ownerName }).count < maximumRecords else {
            throw OneDriveFailure.activityUnavailable
        }
        let id = primary.intent.id
        guard try Phase.allCases.allSatisfy({ try snapshot($0.name(for: id), in: directory) == nil }) else {
            throw OneDriveFailure.activityUnavailable
        }
        let data = try JSONEncoder().encode(Marker(primary))
        guard data.count <= maximumMarkerBytes else { throw OneDriveFailure.activityUnavailable }
        try OperationJournal.writePrivateRecord(data, name: Phase.reserved.name(for: id), anchor: directory)
    }

    static func markReady(_ primary: Reservation, in receipts: DirectoryAnchor) throws {
        try advance(primary, from: .reserved, to: .ready, in: receipts)
    }

    static func hasUnusedSubmission(_ primary: Reservation, in receipts: DirectoryAnchor) throws -> Bool {
        guard primary.intent.draftReplacement != nil,
              let directory = try open(beside: receipts, creating: false) else { return false }
        return try atPhase(.ready, for: primary, in: directory) != nil
    }

    static func claim(_ primary: Reservation, in receipts: DirectoryAnchor) throws {
        try advance(primary, from: .ready, to: .submitted, in: receipts)
    }

    /// Only the live claimant can prove that it never invoked the upload.
    static func restoreUnsentClaim(_ primary: Reservation, in receipts: DirectoryAnchor) throws {
        try advance(primary, from: .submitted, to: .ready, in: receipts)
    }

    private static func advance(_ primary: Reservation, from before: Phase, to after: Phase, in receipts: DirectoryAnchor) throws {
        guard primary.intent.draftReplacement != nil,
              let directory = try open(beside: receipts, creating: false),
              let reservation = try atPhase(before, for: primary, in: directory) else { throw OneDriveFailure.publicationNeedsReview }
        let id = primary.intent.id
        let from = before.name(for: id), to = after.name(for: id)
        try reservation.revalidate(from, in: directory) { try read(from, in: directory) }
        try Task.checkCancellation()
        guard renameatx_np(directory.fd, from, directory.fd, to, UInt32(RENAME_EXCL)) == 0,
              fsync(directory.fd) == 0 else { throw OneDriveFailure.activityUnavailable }
        try directory.validate()
        guard try snapshot(from, in: directory) == nil,
              try snapshot(to, in: directory)?.sameObject(as: reservation.identity) == true,
              try read(to, in: directory) == reservation.intent else { throw OneDriveFailure.activityUnavailable }
    }

    private static func atPhase(_ phase: Phase, for primary: Reservation, in directory: DirectoryAnchor)
        throws -> ProviderRecordReservation<Marker>? {
        let id = primary.intent.id
        let name = phase.name(for: id)
        guard try Phase.allCases.filter({ $0 != phase }).allSatisfy({ try snapshot($0.name(for: id), in: directory) == nil }),
              try snapshot(name, in: directory) != nil else { return nil }
        guard let record = try ProviderRecordReservation.open(name, in: directory, read: { try read(name, in: directory) }),
              record.intent.matches(primary) else { throw OneDriveFailure.activityUnavailable }
        return record
    }

    private static func open(beside receipts: DirectoryAnchor, creating: Bool) throws -> DirectoryAnchor? {
        let state = try DirectoryAnchor(receipts.url.deletingLastPathComponent(), resolve: false)
        try textRequirePrivateDirectory(state)
        try receipts.validate()
        guard try snapshot(receipts.url.lastPathComponent, in: state)?.sameObject(as: receipts.identity) == true else {
            throw OneDriveFailure.activityUnavailable
        }
        if creating, try snapshot(directoryName, in: state) == nil { try installDirectory(in: state) }
        let directory: DirectoryAnchor
        do {
            directory = try state.openDescendant(state.url.appendingPathComponent(directoryName, isDirectory: true))
        } catch FileOperationFailure.notFound where !creating { return nil }
        try textRequirePrivateDirectory(directory)
        guard directory.device == state.device, directory.isOnLocalVolume else { throw OneDriveFailure.activityUnavailable }
        guard try OperationJournal.readPrivateRecord(name: ownerName, anchor: directory, maximumBytes: ownerMarker.count) == ownerMarker
        else { throw OneDriveFailure.activityUnavailable }
        return directory
    }

    private static func installDirectory(in state: DirectoryAnchor) throws {
        let name = ".pending-onedrive-submissions-" + UUID().uuidString
        guard mkdirat(state.fd, name, 0o700) == 0 else { throw OneDriveFailure.activityUnavailable }
        let staging = try state.openDescendant(state.url.appendingPathComponent(name, isDirectory: true))
        guard try OperationJournal.privateDirectoryEntries(in: staging, limit: 1).isEmpty else {
            throw OneDriveFailure.activityUnavailable
        }
        try OperationJournal.writePrivateRecord(ownerMarker, name: ownerName, anchor: staging)
        try staging.validate()
        guard renameatx_np(state.fd, name, state.fd, directoryName, UInt32(RENAME_EXCL)) == 0,
              fsync(state.fd) == 0 else { throw OneDriveFailure.activityUnavailable }
        try state.validate()
        guard try snapshot(directoryName, in: state)?.sameObject(as: staging.identity) == true else {
            throw OneDriveFailure.activityUnavailable
        }
    }

    private static let maximumMarkerBytes = OneDrivePublicationIntent.maximumBytes + 1_024

    private static func read(_ name: String, in directory: DirectoryAnchor) throws -> Marker {
        let data = try OperationJournal.readPrivateRecord(name: name, anchor: directory, maximumBytes: maximumMarkerBytes)
        let marker = try JSONDecoder().decode(Marker.self, from: data)
        try marker.intent.validate()
        guard marker.version == 1, marker.intent.draftReplacement != nil,
              Phase.allCases.contains(where: { $0.name(for: marker.intent.id) == name }) else {
            throw OneDriveFailure.activityUnavailable
        }
        return marker
    }

    private static func snapshot(_ name: String, in directory: DirectoryAnchor) throws -> EntrySnapshot? {
        do { return try EntrySnapshot(parent: directory.fd, name: name) }
        catch FileOperationFailure.notFound { return nil }
    }

    /// The caller already holds the publication namespace lock. A surviving
    /// receipt always keeps its marker, including an ambiguous submission.
    private static func removeOrphans(in directory: DirectoryAnchor, receipts: DirectoryAnchor) throws {
        for name in try OperationJournal.privateDirectoryEntries(in: directory, limit: 66) {
            if PrivateReceiptDirectory.identifier(in: name, prefix: ".pending-") != nil {
                // The receipt namespace lock excludes any live writer. Only
                // items with the writer's generated temporary name qualify.
                let read = { try OperationJournal.readPrivateRecord(name: name, anchor: directory, maximumBytes: maximumMarkerBytes) }
                if let reservation = try? ProviderRecordReservation.open(name, in: directory, read: read) {
                    try? reservation.retire(name, in: directory, read: read)
                }
                continue
            }
            let id = Phase.allCases.lazy.compactMap { PrivateReceiptDirectory.identifier(in: name, prefix: $0.rawValue) }.first
            guard let id, try snapshot(OneDrivePublicationIntent.draftReplacementRecordName(id), in: receipts) == nil,
                  let reservation = try? ProviderRecordReservation.open(name, in: directory, read: { try read(name, in: directory) })
            else { continue }
            try? reservation.retire(name, in: directory) { try read(name, in: directory) }
        }
    }
}
