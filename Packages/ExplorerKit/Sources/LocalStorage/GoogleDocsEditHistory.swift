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
        default: throw GoogleDriveFailure.receiptUnavailable
        }
    }
}

struct GoogleDocsEditRecord: Sendable {
    let intent: GoogleDocsEditIntent
    let acceptedRevision: String?
}

@_spi(ApplicationOwnership)
public struct GoogleDocsEditHistory: Sendable {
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

    func begin(_ intent: GoogleDocsEditIntent) async throws {
        try intent.validate()
        try await storage.locked(create: true) { directory in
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
        }
    }

    func acknowledge(_ intent: GoogleDocsEditIntent, at revision: String) async throws {
        let acknowledgement = Acknowledgement(id: intent.id, revision: revision)
        try acknowledgement.validate(for: intent)
        try await storage.locked(create: false) { directory in
            let area = try Self.area(intent, in: directory)
            try Self.write(acknowledgement, name: Self.acknowledgementName, in: area)
        }
    }

    func find(accountBinding: Data, documentID: String) async throws -> GoogleDocsEditRecord? {
        try await storage.locked(create: false) { directory in
            guard let directory else { return nil }
            let entries = try OperationJournal.privateDirectoryEntries(in: directory, limit: Self.maximumEntries)
            let matches = try Self.readRecords(entries, in: directory).filter {
                $0.intent.accountBinding == accountBinding && $0.intent.documentID == documentID
            }
            guard matches.count <= 1 else { throw GoogleDriveFailure.receiptUnavailable }
            return matches.first
        }
    }

    func retire(_ intent: GoogleDocsEditIntent) async throws {
        try await storage.locked(create: false) { directory in
            guard let directory else { throw GoogleDriveFailure.receiptUnavailable }
            let receipt = try Self.area(intent, in: directory)
            try Self.receipts.retire(receipt, in: directory, id: intent.id)
        }
    }

    private static func area(_ intent: GoogleDocsEditIntent, in directory: DirectoryAnchor?) throws -> DirectoryAnchor {
        guard let directory else { throw GoogleDriveFailure.receiptUnavailable }
        let receipt = try receipts.openActive(intent.id, in: directory)
        guard try readIntent(from: receipt, as: intent.id) == intent else { throw GoogleDriveFailure.receiptUnavailable }
        return receipt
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
            let accepted: String?
            do {
                let acknowledgement: Acknowledgement = try read(acknowledgementName, in: area)
                try acknowledgement.validate(for: intent)
                accepted = acknowledgement.revision
            } catch FileOperationFailure.notFound { accepted = nil }
            return GoogleDocsEditRecord(intent: intent, acceptedRevision: accepted)
        }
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
