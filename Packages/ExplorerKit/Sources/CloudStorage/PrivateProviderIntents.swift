import FileOperations
import Foundation

protocol PrivateProviderIntent: Codable, Equatable, Sendable {
    static var maximumBytes: Int { get }
    var account: Data { get }
    var recordName: String { get }
    func validate() throws
    func overlaps(_ other: Self) -> Bool
}

enum PrivateProviderIntentFailure: Error { case overlapping, capacityReached }

/// Bounded immutable intent files. The namespace lock serializes new records
/// and the record reservation stays held across provider submission.
struct PrivateProviderIntents<Intent: PrivateProviderIntent>: Sendable {
    typealias Reservation = ProviderRecordReservation<Intent>
    private static var capacity: Int { 32 }
    private let records: PrivateProviderRecords

    init(stateDirectory: URL, namespace: PrivateProviderRecords.Namespace) {
        records = .init(stateDirectory: stateDirectory, namespace: namespace)
    }

    func add(_ intent: Intent, conflictsWith: @escaping @Sendable (Intent, Intent) -> Bool = {
        $0.account == $1.account && $0.overlaps($1)
    }) async throws -> Reservation {
        try intent.validate()
        return try await records.locked(create: true) { directory in
            guard let directory else { throw PrivateProviderRecordFailure.unavailable }
            let names = try names(in: directory)
            guard names.count < Self.capacity else { throw PrivateProviderIntentFailure.capacityReached }
            let previous = try names.map { try Self.read($0, in: directory) }
            guard !previous.contains(where: { conflictsWith($0, intent) }) else {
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

    func pending(account: Data, allowingMissingState: Bool = false) async throws -> [Intent] {
        try await pendingWithCapacity(account: account, allowingMissingState: allowingMissingState).entries
    }

    /// Conflict checks include immutable records currently held by another request.
    func contains(account: Data, matching predicate: @escaping @Sendable (Intent) -> Bool) async throws -> Bool {
        try await records.locked(create: false) { directory in
            guard let directory else { return false }
            return try names(in: directory).contains {
                let intent = try Self.read($0, in: directory)
                return intent.account == account && predicate(intent)
            }
        }
    }

    func requireAvailableCapacity() async throws {
        try await records.locked(create: false) { directory in
            if let directory, try names(in: directory).count >= Self.capacity {
                throw PrivateProviderIntentFailure.capacityReached
            }
        }
    }

    func pendingWithCapacity(account: Data, allowingMissingState: Bool = false) async throws -> (entries: [Intent], isAtCapacity: Bool) {
        try await records.locked(create: false, allowingMissingState: allowingMissingState) { directory in
            guard let directory else { return ([], false) }
            let names = try names(in: directory)
            let entries: [Intent] = try names.compactMap { name in
                guard let reservation = try Self.reserve(name, in: directory), reservation.intent.account == account else { return nil }
                return reservation.intent
            }
            return (entries, names.count >= Self.capacity)
        }
    }

    func reserve(_ intent: Intent) async throws -> Reservation {
        try await records.locked(create: false) { directory in
            guard let directory, let reservation = try Self.reserve(intent.recordName, in: directory),
                  reservation.intent == intent else { throw PrivateProviderRecordFailure.unavailable }
            return reservation
        }
    }

    func revalidate(_ reservation: Reservation) async throws {
        try await withReservedDirectory(reservation) { _ in }
    }

    func withReservedDirectory<Value: Sendable>(_ reservation: Reservation,
        _ work: @escaping @Sendable (DirectoryAnchor) throws -> Value) async throws -> Value {
        try await records.locked(create: false) { directory in
            guard let directory else { throw PrivateProviderRecordFailure.unavailable }
            let name = reservation.intent.recordName
            try reservation.revalidate(name, in: directory) { try Self.read(name, in: directory) }
            return try work(directory)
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
