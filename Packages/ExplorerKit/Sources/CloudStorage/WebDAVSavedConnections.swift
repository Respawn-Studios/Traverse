@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import Foundation

/// Remembers checked installations and accounts per provider in the login
/// Keychain. No credential or installation URL goes into browser restoration.
@_spi(ApplicationOwnership)
public actor WebDAVSavedConnections {
    public struct SavedShortcut: Equatable, Sendable, CustomReflectable {
        public let id: UUID
        public let provider: WebDAVProvider
        public let nickname: String?
        fileprivate let revision: Data
        public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
    }

    struct Saved: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
        let item: LoginKeychainItem
        let server: WebDAVServer
        let userID: String
        let credential: WebDAVCredential
        let personalSpace: Data?
        let nickname: String?
        let readOnly: Bool
        let standardRootWriteID: Data?

        var description: String { "<saved WebDAV connection>" }
        var debugDescription: String { description }
        var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
    }

    private struct Record: Codable {
        let version: Int
        let provider: String
        let server: String
        let userID: String
        let login: String
        let secret: String
        let personalSpace: Data?
        var nickname: String?
        let standardRootWriteID: Data?
    }

    enum Namespace: Sendable {
        case development
        case preview(profile: UUID, storage: DevelopmentReviewProfile.Storage)
        case direct

        var servicePrefix: String {
            switch self {
            case .development: "com.respawnstudios.traverse.development.webdav"
            case .preview(let profile, let storage):
                "com.respawnstudios.traverse.preview.\(storage.rawValue).\(profile.uuidString.lowercased()).webdav"
            case .direct: "com.respawnstudios.traverse.direct.webdav"
            }
        }
    }

    private static let maximumRecordBytes = 64 << 10
    private let backend: any VersionedLoginKeychainBackend
    private let namespace: Namespace
    private var busyProviders: Set<WebDAVProvider> = []

    public static func developmentLoginKeychain() -> WebDAVSavedConnections {
        WebDAVSavedConnections(backend: LoginKeychainBackend())
    }

    public static func previewLoginKeychain(profile: UUID, storage: DevelopmentReviewProfile.Storage) -> WebDAVSavedConnections {
        WebDAVSavedConnections(backend: LoginKeychainBackend(), namespace: .preview(profile: profile, storage: storage))
    }

    public static func directLoginKeychain() -> WebDAVSavedConnections {
        WebDAVSavedConnections(backend: LoginKeychainBackend(), namespace: .direct)
    }

    init(backend: any VersionedLoginKeychainBackend, namespace: Namespace = .development) {
        self.backend = backend
        self.namespace = namespace
    }

    /// The connection panel can discover an existing slot without reading its data.
    public func hasSavedConnection(for provider: WebDAVProvider) async throws -> Bool {
        try await perform(for: provider) { backend, slot in
            try Self.binding(backend, at: slot) != nil
        }
    }

    /// The sidebar can read the checked item attributes without loading a
    /// password, token, installation address, or authenticated user ID.
    public func savedShortcut(for provider: WebDAVProvider) async throws -> SavedShortcut? {
        try await perform(for: provider) { backend, slot in
            do {
                let metadata = try backend.readMetadata(service: slot.service, id: slot.id)
                guard slot.matches(metadata.item) else { throw WebDAVFailure.savedConnectionUnavailable }
                return Self.shortcut(for: provider, item: metadata.item, label: metadata.label)
            } catch RemotePasswordFailure.missing { return nil }
        }
    }

    public func savedShortcuts(for provider: WebDAVProvider) async throws -> [SavedShortcut] {
        try await performForCatalogue(provider) { backend, catalogue in
            try catalogue.metadata(in: backend).map { Self.shortcut(for: provider, item: $0.item, label: $0.label) }
        }
    }

    private static func shortcut(for provider: WebDAVProvider, item: LoginKeychainItem, label: String?) -> SavedShortcut {
        let prefix = Self.label(for: provider) + " — "
        let nickname = label.flatMap { label -> String? in
            guard label.hasPrefix(prefix) else { return nil }
            return ConnectionNickname.normalized(String(label.dropFirst(prefix.count)))
        }
        return .init(id: item.id, provider: provider, nickname: nickname, revision: item.bindingDigest)
    }

    public func matches(_ shortcut: SavedShortcut) async throws -> Bool {
        try await perform(for: shortcut.provider, id: shortcut.id) { backend, slot in
            try Self.binding(backend, at: slot)?.bindingDigest == shortcut.revision
        }
    }

    public func forget(_ provider: WebDAVProvider, matching shortcut: SavedShortcut? = nil) async throws {
        try await perform(for: provider, id: shortcut?.id) { backend, slot in
            let item = try Self.binding(backend, at: slot)
            if let shortcut {
                guard shortcut.provider == provider, item?.bindingDigest == shortcut.revision else {
                    throw WebDAVFailure.savedConnectionMissing
                }
            }
            guard let item else { return }
            try Task.checkCancellation()
            try backend.removeVersioned(service: slot.service, item: item)
        }
    }

    func remember(_ client: WebDAVClient, for provider: WebDAVProvider, nickname: String?, readOnly: Bool,
                  addingConnection: Bool = false, standardRootWriteID: Data? = nil) async throws -> SavedShortcut {
        guard let credential = client.credential.appCredential else { throw WebDAVFailure.sessionNotSavable }
        if provider.usesStandardDAV, !Self.validStandardAccount(client.userID) { throw WebDAVFailure.standardPrincipalUnavailable }
        if let standardRootWriteID {
            let allowsStandardRootWrite: Bool = switch namespace {
            case .development, .direct: true
            case .preview: false
            }
            guard provider == .standard, standardRootWriteID.count == 32, allowsStandardRootWrite
            else { throw WebDAVFailure.sessionNotSavable }
        }
        return try await performForCatalogue(provider) { backend, catalogue in
            let slot = try addingConnection ? catalogue.reserveNewSlot(in: backend) : catalogue.legacy
            guard try Self.binding(backend, at: slot) == nil else { throw WebDAVFailure.savedConnectionExists }
            let address = try client.server.endpoint([]).absoluteString
            // Ensure the same parser can reconstruct the saved installation.
            guard (try? WebDAVServer(address: address)) == client.server else {
                throw WebDAVFailure.savedConnectionUnavailable
            }
            let personalSpace = client.personalSpaceBinding
            guard provider.usesPersonalSpace == (personalSpace != nil) else { throw WebDAVFailure.savedConnectionUnavailable }
            // Previous readers must refuse a record whose selected access mode they cannot restore.
            let version = if standardRootWriteID != nil { 5 }
                else if readOnly && (provider == .nextcloud || provider == .ownCloudServer) { 4 }
                else if provider.usesStandardDAV { 3 }
                else { personalSpace == nil ? 1 : 2 }
            let nickname = ConnectionNickname.normalized(nickname)
            let record = Record(version: version, provider: provider.rawValue,
                server: address, userID: client.userID, login: credential.login, secret: credential.secret,
                personalSpace: personalSpace, nickname: nickname, standardRootWriteID: standardRootWriteID)
            return try Self.store(record, provider: provider, backend: backend, slot: slot, replacing: nil)
        }
    }

    public func rename(_ shortcut: SavedShortcut, to nickname: String?) async throws -> SavedShortcut {
        try await perform(for: shortcut.provider, id: shortcut.id) { backend, slot in
            guard let prior = try Self.binding(backend, at: slot), prior.bindingDigest == shortcut.revision else {
                throw WebDAVFailure.savedConnectionMissing
            }
            var (item, bytes) = try backend.readWithBinding(service: slot.service, id: slot.id, matching: shortcut.revision)
            defer { bytes.resetBytes(in: bytes.indices) }
            guard item.bindingDigest == prior.bindingDigest, (1...Self.maximumRecordBytes).contains(bytes.count),
                  var record = try? JSONDecoder().decode(Record.self, from: bytes), record.provider == shortcut.provider.rawValue,
                  Self.validBinding(record, for: shortcut.provider) else { throw WebDAVFailure.savedConnectionUnavailable }
            record.nickname = ConnectionNickname.normalized(nickname)
            return try Self.store(record, provider: shortcut.provider, backend: backend, slot: slot, replacing: prior)
        }
    }

    private static func store(_ record: Record, provider: WebDAVProvider, backend: any VersionedLoginKeychainBackend,
                              slot: VersionedLoginKeychainSlot, replacing prior: LoginKeychainItem?) throws -> SavedShortcut {
        var bytes = try JSONEncoder().encode(record)
        defer { bytes.resetBytes(in: bytes.indices) }
        guard (1...maximumRecordBytes).contains(bytes.count) else { throw WebDAVFailure.savedConnectionUnavailable }
        let item = slot.newItem()
        let label = Self.label(for: provider)
        try Task.checkCancellation()
        try backend.writeVersioned(service: slot.service, item: item, replacing: prior, bytes: bytes,
                                   label: record.nickname.map { label + " — " + $0 } ?? label)
        return .init(id: item.id, provider: provider, nickname: record.nickname, revision: item.bindingDigest)
    }

    func load(_ provider: WebDAVProvider, matching shortcut: SavedShortcut? = nil) async throws -> Saved {
        try await perform(for: provider, id: shortcut?.id) { backend, slot in
            if let shortcut {
                guard shortcut.provider == provider,
                      try Self.binding(backend, at: slot)?.bindingDigest == shortcut.revision else {
                    throw WebDAVFailure.savedConnectionMissing
                }
            }
            let item: LoginKeychainItem
            var bytes: Data
            do { (item, bytes) = try backend.readWithBinding(service: slot.service, id: slot.id, matching: shortcut?.revision) }
            catch RemotePasswordFailure.missing { throw WebDAVFailure.savedConnectionMissing }
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            guard slot.matches(item) else { throw WebDAVFailure.savedConnectionUnavailable }
            if let shortcut, item.bindingDigest != shortcut.revision { throw WebDAVFailure.savedConnectionMissing }
            guard (1...Self.maximumRecordBytes).contains(bytes.count),
                  let record = try? JSONDecoder().decode(Record.self, from: bytes),
                  record.provider == provider.rawValue,
                  Self.validBinding(record, for: provider),
                  let server = try? WebDAVServer(address: record.server),
                  let decoded = record.userID.removingPercentEncoding,
                  WebDAVServer.wireSegment(decoded) == record.userID,
                  let credential = try? WebDAVCredential(login: record.login, secret: record.secret) else {
                throw WebDAVFailure.savedConnectionUnavailable
            }
            try Task.checkCancellation()
            return Saved(item: item, server: server, userID: record.userID, credential: credential,
                         personalSpace: record.personalSpace, nickname: ConnectionNickname.normalized(record.nickname),
                         readOnly: record.version == 4, standardRootWriteID: record.standardRootWriteID)
        }
    }

    private static func label(for provider: WebDAVProvider) -> String { "Traverse " + provider.name }

    func requireCurrent(_ saved: Saved, for provider: WebDAVProvider) async throws {
        try await perform(for: provider, id: saved.item.id) { backend, slot in
            guard let item = try Self.binding(backend, at: slot), item.bindingDigest == saved.item.bindingDigest else {
                throw WebDAVFailure.savedConnectionMissing
            }
        }
    }

    private static func binding(_ backend: any VersionedLoginKeychainBackend, at slot: VersionedLoginKeychainSlot)
        throws -> LoginKeychainItem? {
        let item: LoginKeychainItem
        do { item = try backend.readBinding(service: slot.service, id: slot.id) }
        catch RemotePasswordFailure.missing { return nil }
        guard slot.matches(item) else { throw WebDAVFailure.savedConnectionUnavailable }
        return item
    }

    private static func validBinding(_ record: Record, for provider: WebDAVProvider) -> Bool {
        if record.version == 5 {
            return provider == .standard && record.standardRootWriteID?.count == 32
                && record.personalSpace == nil && validStandardAccount(record.userID)
        }
        guard record.standardRootWriteID == nil else { return false }
        if record.version == 4 {
            return (provider == .nextcloud || provider == .ownCloudServer) && record.personalSpace == nil
        }
        if provider.usesStandardDAV {
            let checkedVersion = record.version == 3 || provider == .synology && record.version == 1
            return checkedVersion && record.personalSpace == nil && validStandardAccount(record.userID)
        }
        if provider.usesPersonalSpace { return record.version == 2 && record.personalSpace?.count == 32 }
        return record.version == 1 && record.personalSpace == nil
    }

    private static func validStandardAccount(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func perform<Value: Sendable>(for provider: WebDAVProvider, id: UUID? = nil,
                                          _ work: @escaping @Sendable (any VersionedLoginKeychainBackend, VersionedLoginKeychainSlot) throws -> Value)
        async throws -> Value {
        try await performForCatalogue(provider) { backend, catalogue in try work(backend, catalogue.slot(for: id)) }
    }

    private func performForCatalogue<Value: Sendable>(_ provider: WebDAVProvider,
        _ work: @escaping @Sendable (any VersionedLoginKeychainBackend, VersionedLoginKeychainCatalogue) throws -> Value) async throws -> Value {
        guard provider.supportsSavedConnection else { throw WebDAVFailure.sessionNotSavable }
        try Task.checkCancellation()
        guard busyProviders.insert(provider).inserted else { throw WebDAVFailure.busy }
        defer { busyProviders.remove(provider) }
        let worker = Task.detached(priority: .userInitiated) { [backend, namespace] in
            try Task.checkCancellation()
            let catalogue = VersionedLoginKeychainCatalogue(legacyService: "\(namespace.servicePrefix).\(provider.rawValue).v1")
            do { return try work(backend, catalogue) }
            catch is CancellationError { throw CancellationError() }
            catch let failure as WebDAVFailure { throw failure }
            catch { throw WebDAVFailure.savedConnectionUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
