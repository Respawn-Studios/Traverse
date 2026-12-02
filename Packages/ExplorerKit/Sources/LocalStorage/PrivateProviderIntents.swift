import FileOperations
import Foundation

protocol PrivateProviderIntent: Codable, Equatable, Sendable {
    static var maximumBytes: Int { get }
    var account: Data { get }
    var recordName: String { get }
    func validate() throws
    func overlaps(_ other: Self) -> Bool
}

enum PrivateProviderIntentFailure: Error { case overlapping }

/// Bounded immutable intent files. The namespace lock serializes new records
/// and the record reservation stays held across provider submission.
struct PrivateProviderIntents<Intent: PrivateProviderIntent>: Sendable {
    typealias Reservation = ProviderRecordReservation<Intent>
    private let records: PrivateProviderRecords

    init(stateDirectory: URL, namespace: PrivateProviderRecords.Namespace) {
        records = .init(stateDirectory: stateDirectory, namespace: namespace)
    }

    func add(_ intent: Intent) async throws -> Reservation {
        try intent.validate()
        return try await records.locked(create: true) { directory in
            guard let directory else { throw PrivateProviderRecordFailure.unavailable }
            let names = try names(in: directory)
            guard names.count < 32 else { throw PrivateProviderRecordFailure.unavailable }
            let previous = try names.map { try Self.read($0, in: directory) }
            guard !previous.contains(where: { $0.account == intent.account && $0.overlaps(intent) }) else {
                throw PrivateProviderIntentFailure.overlapping
            }
            let bytes = try JSONEncoder().encode(intent)
            guard bytes.count <= Intent.maximumBytes else { throw PrivateProviderRecordFailure.unavailable }
            try OperationJournal.writePrivateRecord(bytes, name: intent.recordName, anchor: directory)
            guard let reservation = try Self.reserve(intent.recordName, in: directory), reservation.intent == intent else {
                throw PrivateProviderRecordFailure.unavailable
            }
            return reservation
        }
    }

    func pending(account: Data) async throws -> [Intent] {
        try await records.locked(create: false) { directory in
            guard let directory else { return [] }
            return try names(in: directory).compactMap { name in
                guard let reservation = try Self.reserve(name, in: directory), reservation.intent.account == account else { return nil }
                return reservation.intent
            }
        }
    }

    func reserve(_ intent: Intent) async throws -> Reservation {
        try await records.locked(create: false) { directory in
            guard let directory, let reservation = try Self.reserve(intent.recordName, in: directory),
                  reservation.intent == intent else { throw PrivateProviderRecordFailure.unavailable }
            return reservation
        }
    }

    func retire(_ reservation: Reservation) async throws {
        try await records.locked(create: false) { directory in
            guard let directory else { throw PrivateProviderRecordFailure.unavailable }
            let name = reservation.intent.recordName
            try reservation.retire(name, in: directory) { try Self.read(name, in: directory) }
        }
    }

    private func names(in directory: DirectoryAnchor) throws -> [String] {
        try OperationJournal.privateDirectoryEntries(in: directory, limit: 64)
            .filter { !records.namespace.isInfrastructure($0) }.sorted()
    }

    private static func reserve(_ name: String, in directory: DirectoryAnchor) throws -> Reservation? {
        try Reservation.open(name, in: directory) { try read(name, in: directory) }
    }

    private static func read(_ name: String, in directory: DirectoryAnchor) throws -> Intent {
        let bytes = try OperationJournal.readPrivateRecord(name: name, anchor: directory, maximumBytes: Intent.maximumBytes)
        let intent = try JSONDecoder().decode(Intent.self, from: bytes)
        try intent.validate()
        guard intent.recordName == name else { throw PrivateProviderRecordFailure.unavailable }
        return intent
    }
}
