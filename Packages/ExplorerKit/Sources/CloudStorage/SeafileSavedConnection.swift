@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import Foundation

struct SeafileSavedGrant: Sendable, CustomDebugStringConvertible, CustomReflectable {
    let server: SeafileServer
    let account: String
    let deviceToken: String
    let allowsUploads: Bool
    let allowsNewItems: Bool

    static func validDeviceToken(_ value: String) -> Bool {
        value.utf8.count == 40 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    var debugDescription: String { "<saved Seafile connection>" }
    var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

/// Opted-in desktop tokens for checked installations and accounts.
/// Neither the initial password nor a two-factor code is stored.
@_spi(ApplicationOwnership)
public actor SeafileSavedConnection {
    public struct SavedShortcut: Equatable, Sendable, CustomReflectable {
        public let id: UUID
        public let nickname: String?
        fileprivate let revision: Data
        public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
    }

    struct Snapshot: Sendable {
        let item: LoginKeychainItem
        let grant: SeafileSavedGrant
        let nickname: String?
    }

    private struct Record: Codable {
        let version: Int
        let server: String
        let account: String
        let deviceToken: String
        let allowsUploads: Bool?
        let allowsNewItems: Bool?
        var nickname: String?

        var validPermissions: Bool {
            switch version {
            case 1: allowsUploads == nil && allowsNewItems == nil
            case 2: allowsUploads != nil && allowsNewItems == nil
            case 3: allowsUploads != nil && allowsNewItems != nil && (allowsNewItems == false || allowsUploads == true)
            default: false
            }
        }
    }

    enum Namespace: Sendable {
        case development
        case preview(profile: UUID, storage: DevelopmentReviewProfile.Storage)
        case direct

        var service: String {
            switch self {
            case .development: "com.respawnstudios.traverse.development.seafile.v1"
            case .preview(let profile, let storage):
                "com.respawnstudios.traverse.preview.\(storage.rawValue).\(profile.uuidString.lowercased()).seafile.v1"
            case .direct: "com.respawnstudios.traverse.direct.seafile.v1"
            }
        }
    }

    private static let maximumRecordBytes = 8 << 10
    private let backend: any VersionedLoginKeychainBackend
    private let catalogue: VersionedLoginKeychainCatalogue
    private let remembersWritePreference: Bool
    private var busy = false

    public static func developmentLoginKeychain() -> SeafileSavedConnection {
        .init(backend: LoginKeychainBackend())
    }

    public static func previewLoginKeychain(profile: UUID, storage: DevelopmentReviewProfile.Storage) -> SeafileSavedConnection {
        .init(backend: LoginKeychainBackend(), namespace: .preview(profile: profile, storage: storage))
    }

    public static func directLoginKeychain() -> SeafileSavedConnection {
        .init(backend: LoginKeychainBackend(), namespace: .direct)
    }

    init(backend: any VersionedLoginKeychainBackend, namespace: Namespace = .development) {
        self.backend = backend
        catalogue = VersionedLoginKeychainCatalogue(legacyService: namespace.service)
        switch namespace {
        case .development, .direct: remembersWritePreference = true
        case .preview: remembersWritePreference = false
        }
    }

    /// The initial window needs only an attribute check.
    public func hasSavedConnection() async throws -> Bool {
        try await savedShortcut() != nil
    }

    public func savedShortcut(id: UUID? = nil) async throws -> SavedShortcut? {
        try await perform(id: id) { backend, slot in
            do {
                let metadata = try backend.readMetadata(service: slot.service, id: slot.id)
                guard slot.matches(metadata.item) else { throw SeafileFailure.savedConnectionUnavailable }
                return Self.shortcut(metadata.item, label: metadata.label)
            } catch RemotePasswordFailure.missing { return nil }
        }
    }

    public func savedShortcuts() async throws -> [SavedShortcut] {
        try await performInCatalogue { backend, catalogue in
            try catalogue.metadata(in: backend).map { Self.shortcut($0.item, label: $0.label) }
        }
    }

    private static func shortcut(_ item: LoginKeychainItem, label: String?) -> SavedShortcut {
        let prefix = Self.label + " — "
        let nickname = label.flatMap { $0.hasPrefix(prefix) ? ConnectionNickname.normalized(String($0.dropFirst(prefix.count))) : nil }
        return .init(id: item.id, nickname: nickname, revision: item.bindingDigest)
    }

    public func matches(_ shortcut: SavedShortcut) async throws -> Bool {
        try await perform(id: shortcut.id) { backend, slot in try Self.binding(backend, at: slot)?.bindingDigest == shortcut.revision }
    }

    public func forget(matching shortcut: SavedShortcut? = nil) async throws {
        try await perform(id: shortcut?.id) { backend, slot in
            let item = try Self.binding(backend, at: slot)
            if let shortcut, item?.bindingDigest != shortcut.revision { throw SeafileFailure.savedConnectionMissing }
            guard let item else { return }
            try Task.checkCancellation()
            try backend.removeVersioned(service: slot.service, item: item)
        }
    }

    @discardableResult func remember(_ grant: SeafileSavedGrant, nickname: String? = nil, addingConnection: Bool = false) async throws -> SavedShortcut {
        let remembersWritePreference = remembersWritePreference
        let name = ConnectionNickname.normalized(nickname)
        return try await performInCatalogue { backend, catalogue in
            let slot = try addingConnection ? catalogue.reserveNewSlot(in: backend) : catalogue.legacy
            guard try Self.binding(backend, at: slot) == nil else { throw SeafileFailure.savedConnectionExists }
            let address = try grant.server.savedAddress()
            guard (try? SeafileServer(address: address)) == grant.server,
                  WebDAVServer.validCredential(grant.account, limit: 1_024),
                  SeafileSavedGrant.validDeviceToken(grant.deviceToken) else { throw SeafileFailure.savedConnectionUnavailable }
            let record = Record(version: 3, server: address, account: grant.account,
                deviceToken: grant.deviceToken, allowsUploads: remembersWritePreference && grant.allowsUploads,
                allowsNewItems: remembersWritePreference && grant.allowsNewItems, nickname: name)
            return try Self.store(record, in: slot, using: backend, replacing: nil)
        }
    }

    public func rename(_ shortcut: SavedShortcut, to nickname: String) async throws -> SavedShortcut {
        guard let name = ConnectionNickname.normalized(nickname) else { throw SeafileFailure.savedConnectionUnavailable }
        return try await perform(id: shortcut.id) { backend, slot in
            guard let prior = try Self.binding(backend, at: slot), prior.bindingDigest == shortcut.revision else {
                throw SeafileFailure.savedConnectionMissing
            }
            var (item, bytes) = try backend.readWithBinding(service: slot.service, id: slot.id, matching: shortcut.revision)
            defer { bytes.resetBytes(in: bytes.indices) }
            guard item.bindingDigest == prior.bindingDigest, (1...Self.maximumRecordBytes).contains(bytes.count),
                  var record = try? JSONDecoder().decode(Record.self, from: bytes), record.validPermissions
            else { throw SeafileFailure.savedConnectionUnavailable }
            record.nickname = name
            return try Self.store(record, in: slot, using: backend, replacing: prior)
        }
    }

    private static func store(_ record: Record, in slot: VersionedLoginKeychainSlot, using backend: any VersionedLoginKeychainBackend,
                              replacing prior: LoginKeychainItem?) throws -> SavedShortcut {
        var bytes = try JSONEncoder().encode(record)
        defer { bytes.resetBytes(in: bytes.indices) }
        guard bytes.count <= maximumRecordBytes else { throw SeafileFailure.savedConnectionUnavailable }
        let item = slot.newItem()
        try Task.checkCancellation()
        try backend.writeVersioned(service: slot.service, item: item, replacing: prior, bytes: bytes,
            label: record.nickname.map { label + " — " + $0 } ?? label)
        return .init(id: item.id, nickname: record.nickname, revision: item.bindingDigest)
    }

    func load(matching shortcut: SavedShortcut? = nil) async throws -> Snapshot {
        let remembersWritePreference = remembersWritePreference
        return try await perform(id: shortcut?.id) { backend, slot in
            if let shortcut, try Self.binding(backend, at: slot)?.bindingDigest != shortcut.revision {
                throw SeafileFailure.savedConnectionMissing
            }
            let item: LoginKeychainItem
            var bytes: Data
            do { (item, bytes) = try backend.readWithBinding(service: slot.service, id: slot.id, matching: shortcut?.revision) }
            catch RemotePasswordFailure.missing { throw SeafileFailure.savedConnectionMissing }
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            if let shortcut, item.bindingDigest != shortcut.revision { throw SeafileFailure.savedConnectionMissing }
            guard slot.matches(item), (1...Self.maximumRecordBytes).contains(bytes.count),
                  let record = try? JSONDecoder().decode(Record.self, from: bytes),
                  record.validPermissions,
                  record.nickname.map({ ConnectionNickname.normalized($0) == $0 }) != false,
                  let server = try? SeafileServer(address: record.server), try server.savedAddress() == record.server,
                  WebDAVServer.validCredential(record.account, limit: 1_024),
                  SeafileSavedGrant.validDeviceToken(record.deviceToken) else { throw SeafileFailure.savedConnectionUnavailable }
            try Task.checkCancellation()
            return Snapshot(item: item, grant: .init(server: server, account: record.account, deviceToken: record.deviceToken,
                allowsUploads: remembersWritePreference && record.allowsUploads == true,
                allowsNewItems: remembersWritePreference && record.allowsNewItems == true), nickname: record.nickname)
        }
    }

    private static let label = "Traverse Seafile"

    func requireCurrent(_ saved: Snapshot) async throws {
        try await perform(id: saved.item.id) { backend, slot in
            guard let item = try Self.binding(backend, at: slot), item.bindingDigest == saved.item.bindingDigest
            else { throw SeafileFailure.savedConnectionMissing }
        }
    }

    private static func binding(_ backend: any VersionedLoginKeychainBackend, at slot: VersionedLoginKeychainSlot)
        throws -> LoginKeychainItem? {
        let item: LoginKeychainItem
        do { item = try backend.readBinding(service: slot.service, id: slot.id) }
        catch RemotePasswordFailure.missing { return nil }
        guard slot.matches(item) else { throw SeafileFailure.savedConnectionUnavailable }
        return item
    }

    private func perform<Value: Sendable>(id: UUID? = nil,
        _ work: @escaping @Sendable (any VersionedLoginKeychainBackend, VersionedLoginKeychainSlot) throws -> Value
    ) async throws -> Value {
        try await performInCatalogue { backend, catalogue in try work(backend, catalogue.slot(for: id)) }
    }

    private func performInCatalogue<Value: Sendable>(
        _ work: @escaping @Sendable (any VersionedLoginKeychainBackend, VersionedLoginKeychainCatalogue) throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        guard !busy else { throw SeafileFailure.busy }
        busy = true
        defer { busy = false }
        let worker = Task.detached(priority: .userInitiated) { [backend, catalogue] in
            try Task.checkCancellation()
            do { return try work(backend, catalogue) }
            catch is CancellationError { throw CancellationError() }
            catch let failure as SeafileFailure { throw failure }
            catch { throw SeafileFailure.savedConnectionUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
