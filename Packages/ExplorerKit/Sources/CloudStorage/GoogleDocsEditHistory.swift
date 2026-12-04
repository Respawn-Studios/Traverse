import FileOperations
import Foundation

/// The document and hashes are retained through an uncertain send. Neither
/// the paragraph, edited bytes, nor account credentials enter the record.
struct GoogleDocsEditIntent: Codable, Equatable, Sendable {
    let version: Int
    let id: UUID
    let accountBinding: Data
    let documentID: String
    let tabID: String
    let beforeRevision: String
    let index: Int
    let length: Int
    let beforeDigest: Data
    let expectedDigest: Data
    var removedLength: Int? = nil

    func validate() throws {
        guard accountBinding.count == 32, GoogleDriveDesktopPicker.validFileID(documentID),
              GoogleDocsTextRevision.bounded(tabID, maximum: 128),
              GoogleDocsTextRevision.bounded(beforeRevision, maximum: 1_024),
              beforeDigest.count == 32, expectedDigest.count == 32, beforeDigest != expectedDigest else {
            throw GoogleDriveFailure.receiptUnavailable
        }
        switch version {
        case 1 where removedLength == nil && (2...GoogleDocsTextRevision.maximumTextBytes).contains(index)
            && (1...128).contains(length): return
        case 2 where index == 1 && (2...128).contains(length) && removedLength.map((2...128).contains) == true: return
        case 3 where index == 1 && (0...128).contains(length):
            let previousLength = removedLength ?? 0
            guard (0...128).contains(previousLength), previousLength + length > 0,
                  min(previousLength, length) < 2 else { throw GoogleDriveFailure.receiptUnavailable }
            return
        case 4 where (1...GoogleDocsTextRevision.maximumTextBytes + 1).contains(index)
            && (0...128).contains(length) && removedLength.map((0...128).contains) == true:
            guard (removedLength ?? 0) + length > 0 else { throw GoogleDriveFailure.receiptUnavailable }
            return
        default: throw GoogleDriveFailure.receiptUnavailable
        }
    }
}

struct GoogleDocsEditRecord: Equatable, Sendable {
    let intent: GoogleDocsEditIntent
    let acceptedRevision: String?
}

@_spi(ApplicationOwnership)
public struct GoogleDocsEditHistory: Sendable {
    struct Reservation: Sendable {
        let record: GoogleDocsEditRecord
        fileprivate let lease: ProviderRecordReservation<GoogleDocsEditIntent>
        fileprivate let namespace: EntrySnapshot
        fileprivate let directory: EntrySnapshot

        var identity: EntrySnapshot { lease.identity }
    }

    enum Lookup: Sendable {
        case missing, inProgress, reserved(Reservation)
    }

    private struct Acknowledgement: Codable {
        let id: UUID
        let revision: String

        func validate(for intent: GoogleDocsEditIntent) throws {
            guard id == intent.id, revision != intent.beforeRevision,
                  GoogleDocsTextRevision.bounded(revision, maximum: 1_024) else { throw GoogleDriveFailure.receiptUnavailable }
        }
    }

    private static let activePrefix = "edit-", retiredPrefix = "retired-"
    private static let maximumEntries = 32, maximumRecords = 12, maximumBytes = 4_096
    private static let intentName = "intent.json", acknowledgementName = "acknowledgement.json"
    private static let receipts = PrivateReceiptDirectory(activePrefix: activePrefix, retiredPrefix: retiredPrefix,
        payloadNames: [intentName, acknowledgementName], maximumPayloadBytes: maximumBytes)
    private let storage: GoogleDriveRecordStorage

    public init(stateDirectory: URL) { storage = .init(stateDirectory: stateDirectory, namespace: .documentEdits) }

    func begin(_ intent: GoogleDocsEditIntent) async throws -> Reservation {
        try intent.validate()
        return try await storage.locked(create: true) { directory in
            guard let directory else { throw GoogleDriveFailure.receiptUnavailable }
            let entries = try OperationJournal.privateDirectoryEntries(in: directory, limit: Self.maximumEntries)
            let current = try Self.readRecords(entries, in: directory, cleaningPrivateRetirement: true)
            guard !current.contains(where: {
                $0.intent.accountBinding == intent.accountBinding && $0.intent.documentID == intent.documentID
            }) else { throw GoogleDriveFailure.documentEditNeedsReview }
            guard current.count < Self.maximumRecords,
                  try OperationJournal.privateDirectoryEntries(in: directory, limit: Self.maximumEntries).count < Self.maximumEntries else {
                throw GoogleDriveFailure.receiptUnavailable
            }
            let receipt = try textCreatePrivateDirectory(parent: directory, name: Self.activePrefix + intent.id.uuidString, owner: intent.id)
            try Self.write(intent, name: Self.intentName, in: receipt)
            guard let reservation = try Self.reserve(intent.id, in: directory),
                  reservation.record == .init(intent: intent, acceptedRevision: nil) else {
                throw GoogleDriveFailure.receiptUnavailable
            }
            return reservation
        }
    }

    func acknowledge(_ reservation: Reservation, at revision: String) async throws -> Reservation {
        let intent = reservation.record.intent
        let acknowledgement = Acknowledgement(id: intent.id, revision: revision)
        try acknowledgement.validate(for: intent)
        return try await storage.locked(create: false) { directory in
            let area = try Self.area(reservation, in: directory)
            try Self.revalidate(reservation, in: area)
            try Self.write(acknowledgement, name: Self.acknowledgementName, in: area)
            return .init(record: .init(intent: intent, acceptedRevision: revision), lease: reservation.lease,
                namespace: reservation.namespace, directory: reservation.directory)
        }
    }

    func reserveExisting(accountBinding: Data, documentID: String) async throws -> Lookup {
        try await storage.locked(create: false) { directory in
            guard let directory else { return .missing }
            let entries = try OperationJournal.privateDirectoryEntries(in: directory, limit: Self.maximumEntries)
            let matches = try Self.readRecords(entries, in: directory).filter {
                $0.intent.accountBinding == accountBinding && $0.intent.documentID == documentID
            }
            guard matches.count <= 1 else { throw GoogleDriveFailure.receiptUnavailable }
            guard let match = matches.first else { return .missing }
            guard let reservation = try Self.reserve(match.intent.id, in: directory) else { return .inProgress }
            guard reservation.record == match else { throw GoogleDriveFailure.receiptUnavailable }
            return .reserved(reservation)
        }
    }

    func retire(_ reservation: Reservation) async throws {
        try await storage.locked(create: false) { directory in
            guard let directory else { throw GoogleDriveFailure.receiptUnavailable }
            let area = try Self.area(reservation, in: directory)
            try Self.receipts.retire(area, in: directory, id: reservation.record.intent.id, beforeRename: {
                try Self.revalidate(reservation, in: area)
                try Task.checkCancellation()
            })
        }
    }

    private static func reserve(_ id: UUID, in directory: DirectoryAnchor) throws -> Reservation? {
        let area = try receipts.openActive(id, in: directory)
        guard let lease = try ProviderRecordReservation<GoogleDocsEditIntent>.open(intentName, in: area, read: {
            try readIntent(from: area, as: id)
        }) else { return nil }
        let record = try readRecord(lease.intent, in: area)
        return .init(record: record, lease: lease, namespace: directory.identity, directory: area.identity)
    }

    private static func area(_ reservation: Reservation, in directory: DirectoryAnchor?) throws -> DirectoryAnchor {
        guard let directory, directory.identity.sameObject(as: reservation.namespace) else {
            throw GoogleDriveFailure.receiptUnavailable
        }
        let area = try receipts.openActive(reservation.record.intent.id, in: directory)
        guard area.identity.sameObject(as: reservation.directory) else { throw GoogleDriveFailure.receiptUnavailable }
        return area
    }

    private static func revalidate(_ reservation: Reservation, in area: DirectoryAnchor) throws {
        let intent = reservation.record.intent
        guard try readRecord(intent, in: area) == reservation.record else { throw GoogleDriveFailure.receiptUnavailable }
        try reservation.lease.revalidate(intentName, in: area) { try readIntent(from: area, as: intent.id) }
    }

    private static func readRecords(_ entries: [String], in directory: DirectoryAnchor,
                                    cleaningPrivateRetirement: Bool = false) throws -> [GoogleDocsEditRecord] {
        try entries.sorted().compactMap { name in
            if GoogleDriveRecordStorage.Namespace.documentEdits.isInfrastructure(name) { return nil }
            if PrivateReceiptDirectory.identifier(in: name, prefix: retiredPrefix) != nil {
                // A settled private record can finish retirement on a later
                // visit. This branch cannot reclassify an active intent.
                if cleaningPrivateRetirement { try? receipts.removeRetired(name, in: directory) }
                return nil
            }
            guard let id = PrivateReceiptDirectory.identifier(in: name, prefix: activePrefix) else {
                throw GoogleDriveFailure.receiptUnavailable
            }
            let area = try receipts.openActive(id, in: directory)
            let intent: GoogleDocsEditIntent
            do { intent = try readIntent(from: area, as: id) }
            catch FileOperationFailure.notFound {
                // A send cannot precede the initial exclusive intent write.
                let prepared = try OperationJournal.privateDirectoryEntries(in: area, limit: 5)
                guard !prepared.contains(acknowledgementName) else { throw GoogleDriveFailure.receiptUnavailable }
                if cleaningPrivateRetirement { try receipts.retire(area, in: directory, id: id) }
                return nil
            }
            return try readRecord(intent, in: area)
        }
    }

    private static func readRecord(_ intent: GoogleDocsEditIntent, in area: DirectoryAnchor) throws -> GoogleDocsEditRecord {
        let accepted: String?
        do {
            let acknowledgement: Acknowledgement = try read(acknowledgementName, in: area)
            try acknowledgement.validate(for: intent)
            accepted = acknowledgement.revision
        } catch FileOperationFailure.notFound { accepted = nil }
        return .init(intent: intent, acceptedRevision: accepted)
    }

    private static func readIntent(from area: DirectoryAnchor, as id: UUID) throws -> GoogleDocsEditIntent {
        let intent: GoogleDocsEditIntent = try read(intentName, in: area)
        try intent.validate()
        guard intent.id == id else { throw GoogleDriveFailure.receiptUnavailable }
        return intent
    }

    private static func read<Record: Decodable>(_ name: String, in area: DirectoryAnchor) throws -> Record {
        let bytes = try OperationJournal.readPrivateRecord(name: name, anchor: area, maximumBytes: maximumBytes)
        return try JSONDecoder().decode(Record.self, from: bytes)
    }

    private static func write<Record: Encodable>(_ record: Record, name: String, in area: DirectoryAnchor) throws {
        let bytes = try JSONEncoder().encode(record)
        guard bytes.count <= maximumBytes else { throw GoogleDriveFailure.receiptUnavailable }
        try OperationJournal.writePrivateRecord(bytes, name: name, anchor: area)
    }
}
