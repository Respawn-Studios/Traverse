@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import Foundation

struct KDriveSavedGrant: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let account: KDriveRESTAccount
    let token: String

    var isUsable: Bool {
        account.userID > 0 && account.organizationID > 0 && account.driveID > 0 && Self.validToken(token)
    }

    static func validToken(_ value: String) -> Bool {
        (16...4096).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || [45, 46, 95, 126, 43, 47, 61].contains($0)
        }
    }

    var description: String { "<saved kDrive connection>" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public actor KDriveSavedConnection {
    public enum Failure: Error, Equatable, Sendable {
        case busy, missing, unavailable
    }

    public struct SavedShortcut: Equatable, Sendable, CustomReflectable {
        public let id: UUID
        public let nickname: String?
        fileprivate let revision: Data

        public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
    }

    struct Snapshot: Sendable, CustomReflectable {
        fileprivate let item: LoginKeychainItem
        let grant: KDriveSavedGrant
        let permitsFileCopies: Bool
        let permitsFileRenames: Bool
        let permitsEmptyFolderRenames: Bool

        var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
    }

    private struct Record: Codable {
        let version: Int
        let userID: Int64
        let organizationID: Int64
        let driveID: Int64
        let token: String
        let permitsFileCopies: Bool?
        let permitsFileRenames: Bool?
        let permitsEmptyFolderRenames: Bool?

        init(_ grant: KDriveSavedGrant, permittingFileCopies: Bool, permittingFileRenames: Bool,
             permittingEmptyFolderRenames: Bool) {
            self.version = if permittingEmptyFolderRenames { 4 }
                else if permittingFileRenames { 3 } else if permittingFileCopies { 2 } else { 1 }
            self.userID = grant.account.userID
            self.organizationID = grant.account.organizationID
            self.driveID = grant.account.driveID
            self.token = grant.token
            self.permitsFileCopies = permittingFileCopies ? true : nil
            self.permitsFileRenames = permittingFileRenames ? true : nil
            self.permitsEmptyFolderRenames = permittingEmptyFolderRenames ? true : nil
        }

        var hasValidPermissions: Bool {
            switch version {
            case 1: permitsFileCopies == nil && permitsFileRenames == nil && permitsEmptyFolderRenames == nil
            case 2: permitsFileCopies == true && permitsFileRenames == nil && permitsEmptyFolderRenames == nil
            case 3: permitsFileCopies != false && permitsFileRenames == true && permitsEmptyFolderRenames == nil
            case 4: permitsFileCopies != false && permitsFileRenames == true && permitsEmptyFolderRenames == true
            default: false
            }
        }

        var grant: KDriveSavedGrant {
            .init(account: .init(userID: userID, organizationID: organizationID, driveID: driveID), token: token)
        }
    }

    enum Namespace: Sendable {
        case development
        case preview(profile: UUID, storage: DevelopmentReviewProfile.Storage)
        case direct

        var service: String {
            switch self {
            case .development: "com.respawnstudios.traverse.development.kdrive-api.v1"
            case .preview(let profile, let storage):
                "com.respawnstudios.traverse.preview.\(storage.rawValue).\(profile.uuidString.lowercased()).kdrive-api.v1"
            case .direct: "com.respawnstudios.traverse.direct.kdrive-api.v1"
            }
        }
    }

    private static let label = "Traverse kDrive API"
    private static let maximumRecordBytes = 8 << 10

    private let backend: any LoginKeychainCatalogueBackend
    private let catalogue: VersionedLoginKeychainCatalogue
    private var busy = false

    public static func developmentLoginKeychain() -> KDriveSavedConnection {
        .init(backend: LoginKeychainBackend())
    }

    public static func previewLoginKeychain(profile: UUID, storage: DevelopmentReviewProfile.Storage) -> KDriveSavedConnection {
        .init(backend: LoginKeychainBackend(), namespace: .preview(profile: profile, storage: storage))
    }

    public static func directLoginKeychain() -> KDriveSavedConnection {
        .init(backend: LoginKeychainBackend(), namespace: .direct)
    }

    #if DEBUG
    @_spi(Qualification)
    public static func generatedMemoryQualification() -> KDriveSavedConnection {
        .init(backend: GeneratedKDriveKeychain())
    }
    #endif

    init(backend: any LoginKeychainCatalogueBackend, namespace: Namespace = .development) {
        self.backend = backend
        self.catalogue = VersionedLoginKeychainCatalogue(legacyService: namespace.service)
    }

    /// Catalogue views use Keychain attributes and never load the bearer.
    public func savedShortcuts() async throws -> [SavedShortcut] {
        let catalogue = self.catalogue
        return try await perform { backend in
            try catalogue.metadata(in: backend).filter { $0.item.id != catalogue.legacy.id }
                .map { Self.shortcut($0.item, label: $0.label) }
        }
    }

    @discardableResult
    func remember(_ grant: KDriveSavedGrant, nickname: String? = nil,
                  permittingFileCopies: Bool = false, permittingFileRenames: Bool = false,
                  permittingEmptyFolderRenames: Bool = false) async throws -> SavedShortcut {
        guard grant.isUsable, !permittingEmptyFolderRenames || permittingFileRenames else { throw Failure.unavailable }
        let name = ConnectionNickname.normalized(nickname)
        let catalogue = self.catalogue
        return try await perform { backend in
            let slot = try catalogue.reserveNewSlot(in: backend)
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            var bytes = try encoder.encode(Record(grant, permittingFileCopies: permittingFileCopies,
                permittingFileRenames: permittingFileRenames, permittingEmptyFolderRenames: permittingEmptyFolderRenames))
            defer { bytes.resetBytes(in: bytes.indices) }
            guard (1...Self.maximumRecordBytes).contains(bytes.count) else { throw Failure.unavailable }
            let item = slot.newItem(), label = name.map { Self.label + " — " + $0 } ?? Self.label
            try Task.checkCancellation()
            try backend.writeVersioned(service: slot.service, item: item, replacing: nil, bytes: bytes, label: label)
            return Self.shortcut(item, label: label)
        }
    }

    public func rename(_ shortcut: SavedShortcut, to nickname: String) async throws -> SavedShortcut {
        guard let name = ConnectionNickname.normalized(nickname) else { throw Failure.unavailable }
        let catalogue = self.catalogue
        return try await perform { backend in
            let slot = try Self.slot(for: shortcut.id, in: catalogue)
            let prior = try Self.requireBinding(in: slot, revision: shortcut.revision, using: backend)
            let item = slot.newItem(), label = Self.label + " — " + name
            try Task.checkCancellation()
            try backend.relabel(service: slot.service, replacing: prior, with: item, label: label)
            return Self.shortcut(item, label: label)
        }
    }

    public func forget(matching shortcut: SavedShortcut) async throws {
        let catalogue = self.catalogue
        try await perform { backend in
            let slot = try Self.slot(for: shortcut.id, in: catalogue)
            let item = try Self.requireBinding(in: slot, revision: shortcut.revision, using: backend)
            try Task.checkCancellation()
            try backend.removeVersioned(service: slot.service, item: item)
        }
    }

    func load(matching shortcut: SavedShortcut) async throws -> Snapshot {
        let catalogue = self.catalogue
        return try await perform { backend in
            let slot = try Self.slot(for: shortcut.id, in: catalogue)
            var (item, bytes) = try backend.readWithBinding(service: slot.service, id: slot.id, matching: shortcut.revision)
            defer { bytes.resetBytes(in: bytes.indices) }
            guard slot.matches(item), item.bindingDigest == shortcut.revision else { throw Failure.missing }
            guard (1...Self.maximumRecordBytes).contains(bytes.count),
                  let record = try? JSONDecoder().decode(Record.self, from: bytes), record.hasValidPermissions
            else { throw Failure.unavailable }
            let grant = record.grant
            guard grant.isUsable else { throw Failure.unavailable }
            try Task.checkCancellation()
            return Snapshot(item: item, grant: grant, permitsFileCopies: record.permitsFileCopies == true,
                permitsFileRenames: record.permitsFileRenames == true, permitsEmptyFolderRenames: record.permitsEmptyFolderRenames == true)
        }
    }

    func requireCurrent(_ snapshot: Snapshot) async throws {
        let catalogue = self.catalogue
        try await perform { backend in
            let slot = try Self.slot(for: snapshot.item.id, in: catalogue)
            _ = try Self.requireBinding(in: slot, revision: snapshot.item.bindingDigest, using: backend)
        }
    }

    private static func slot(for id: UUID, in catalogue: VersionedLoginKeychainCatalogue) throws -> VersionedLoginKeychainSlot {
        guard id != catalogue.legacy.id else { throw Failure.missing }
        return catalogue.slot(for: id)
    }

    private static func requireBinding(in slot: VersionedLoginKeychainSlot, revision: Data,
                                       using backend: any VersionedLoginKeychainBackend) throws -> LoginKeychainItem {
        let item = try backend.readBinding(service: slot.service, id: slot.id)
        guard slot.matches(item), item.bindingDigest == revision else { throw Failure.missing }
        return item
    }

    private static func shortcut(_ item: LoginKeychainItem, label: String?) -> SavedShortcut {
        let prefix = Self.label + " — "
        let nickname = label.flatMap {
            $0.hasPrefix(prefix) ? ConnectionNickname.normalized(String($0.dropFirst(prefix.count))) : nil
        }
        return .init(id: item.id, nickname: nickname, revision: item.bindingDigest)
    }

    private func perform<Value: Sendable>(_ work: @escaping @Sendable (any LoginKeychainCatalogueBackend) throws -> Value)
        async throws -> Value {
        try Task.checkCancellation()
        guard !busy else { throw Failure.busy }
        busy = true
        defer { busy = false }
        // Security framework calls can block. Keep one off-actor operation in flight.
        let task = Task.detached(priority: .userInitiated) { [backend] in
            try Task.checkCancellation()
            do { return try work(backend) }
            catch is CancellationError { throw CancellationError() }
            catch let failure as Failure { throw failure }
            catch RemotePasswordFailure.missing, RemotePasswordFailure.bindingMismatch { throw Failure.missing }
            catch { throw Failure.unavailable }
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}

#if DEBUG
private final class GeneratedKDriveKeychain: LoginKeychainCatalogueBackend, @unchecked Sendable {
    private struct Key: Hashable { let service: String; let id: UUID }
    private struct Entry { let item: LoginKeychainItem; let bytes: Data; let label: String }
    private var entries: [Key: Entry] = [:]
    private let lock = NSLock()

    func readWithBinding(service: String, id: UUID, matching revision: Data?) throws -> (item: LoginKeychainItem, bytes: Data) {
        try lock.withLock {
            guard let entry = entries[.init(service: service, id: id)],
                  revision.map({ $0 == entry.item.bindingDigest }) != false else { throw RemotePasswordFailure.missing }
            return (entry.item, entry.bytes)
        }
    }

    func readBinding(service: String, id: UUID) throws -> LoginKeychainItem {
        try readMetadata(service: service, id: id).item
    }

    func readMetadata(service: String, id: UUID) throws -> (item: LoginKeychainItem, label: String?) {
        try lock.withLock {
            guard let entry = entries[.init(service: service, id: id)] else { throw RemotePasswordFailure.missing }
            return (entry.item, entry.label)
        }
    }

    func listMetadata(service: String) throws -> [(item: LoginKeychainItem, label: String?)] {
        lock.withLock { entries.compactMap { $0.key.service == service ? ($0.value.item, $0.value.label) : nil } }
    }

    func writeVersioned(service: String, item: LoginKeychainItem, replacing prior: LoginKeychainItem?, bytes: Data,
                        label: String) throws {
        try lock.withLock {
            let key = Key(service: service, id: item.id)
            guard entries[key]?.item.bindingDigest == prior?.bindingDigest else { throw RemotePasswordFailure.bindingMismatch }
            entries[key] = .init(item: item, bytes: bytes, label: label)
        }
    }

    func removeVersioned(service: String, item: LoginKeychainItem) throws {
        try lock.withLock {
            let key = Key(service: service, id: item.id)
            guard entries[key]?.item.bindingDigest == item.bindingDigest else { throw RemotePasswordFailure.bindingMismatch }
            entries[key] = nil
        }
    }
}
#endif
