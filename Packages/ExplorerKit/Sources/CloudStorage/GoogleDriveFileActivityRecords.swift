import FileOperations
import Foundation

protocol GoogleDriveFileActivityIntent: Codable, Equatable, Sendable {
    static var maximumRecordBytes: Int { get }
    static var outstandingFailure: GoogleDriveFailure { get }
    var accountBinding: Data { get }
    var recordName: String { get }
    func validate() throws
    func conflicts(with other: Self) -> Bool
}

extension GoogleDriveFileActivityIntent {
    static var maximumRecordBytes: Int { 4_096 }
}

/// Owns private record custody for a metadata change to an existing Drive ID.
/// Each intent supplies its stable record name and account-local conflict rule.
struct GoogleDriveFileActivityRecords<Intent: GoogleDriveFileActivityIntent>: Sendable {
    typealias Reservation = ProviderRecordReservation<Intent>
    private let storage: GoogleDriveRecordStorage

    init(stateDirectory: URL, namespace: GoogleDriveRecordStorage.Namespace) {
        storage = .init(stateDirectory: stateDirectory, namespace: namespace)
    }

    func add(_ intent: Intent) async throws -> Reservation {
        try intent.validate()
        return try await storage.locked(create: true) { directory in
            guard let directory else { throw GoogleDriveFailure.receiptUnavailable }
            let names = try self.entries(in: directory)
            guard names.count < 32 else { throw GoogleDriveFailure.receiptUnavailable }
            let existing = try names.map { try Self.read($0, in: directory) }
            guard !existing.contains(where: { $0.accountBinding == intent.accountBinding && intent.conflicts(with: $0) }) else {
                throw Intent.outstandingFailure
            }
            let data = try JSONEncoder().encode(intent), name = intent.recordName
            guard data.count <= Intent.maximumRecordBytes else { throw GoogleDriveFailure.receiptUnavailable }
            try OperationJournal.writePrivateRecord(data, name: name, anchor: directory)
            guard let receipt = try Self.reserve(name, in: directory), receipt.intent == intent else {
                throw GoogleDriveFailure.receiptUnavailable
            }
            return receipt
        }
    }

    func pending(in account: Data) async throws -> [Intent] {
        try await storage.locked(create: false) { directory in
            guard let directory else { return [] }
            return try self.entries(in: directory).compactMap { name in
                guard let receipt = try Self.reserve(name, in: directory), receipt.intent.accountBinding == account else { return nil }
                return receipt.intent
            }
        }
    }

    func reserveReview(_ intent: Intent) async throws -> Reservation {
        try await storage.locked(create: false) { directory in
            guard let directory, let receipt = try Self.reserve(intent.recordName, in: directory), receipt.intent == intent else {
                throw GoogleDriveFailure.receiptUnavailable
            }
            return receipt
        }
    }

    func retire(_ receipt: Reservation) async throws {
        try await storage.locked(create: false) { directory in
            guard let directory else { throw GoogleDriveFailure.receiptUnavailable }
            let name = receipt.intent.recordName
            try receipt.retire(name, in: directory) { try Self.read(name, in: directory) }
        }
    }

    private func entries(in directory: DirectoryAnchor) throws -> [String] {
        try OperationJournal.privateDirectoryEntries(in: directory, limit: 64)
            .filter { !storage.namespace.isInfrastructure($0) }.sorted()
    }

    private static func reserve(_ name: String, in directory: DirectoryAnchor) throws -> Reservation? {
        try Reservation.open(name, in: directory) { try read(name, in: directory) }
    }

    private static func read(_ name: String, in directory: DirectoryAnchor) throws -> Intent {
        let data = try OperationJournal.readPrivateRecord(name: name, anchor: directory, maximumBytes: Intent.maximumRecordBytes)
        let intent = try JSONDecoder().decode(Intent.self, from: data)
        try intent.validate()
        guard intent.recordName == name else { throw GoogleDriveFailure.receiptUnavailable }
        return intent
    }
}
