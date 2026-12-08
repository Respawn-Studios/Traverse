import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) import ExplorerCore
import Foundation

struct DropboxSavedGrant: Sendable, CustomDebugStringConvertible, CustomReflectable {
    let appKey: String
    let account: Data
    let refreshToken: String
    let allowsNewItems: Bool
    var access: DropboxAccess = .appFolder
    var allowsPersonalFolderCreation = false
    var personalFileAccess: DropboxPersonalFileAccess = .disabled
    var nickname: String? = nil
    var debugDescription: String { "<saved Dropbox sign-in>" }
    var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    static func validRefreshToken(_ value: String) -> Bool {
        (1...8_192).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    var requestedScopes: [String] {
        DropboxConsent.scopes(allowingNewItems: allowsNewItems || allowsPersonalFolderCreation || personalFileAccess.allowsNewFiles)
    }

    func refreshRequest() -> URLRequest {
        var request = URLRequest(url: DropboxEndpoint.token.url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = NativeOAuthPKCE.formBody([
            .init(name: "grant_type", value: "refresh_token"),
            .init(name: "client_id", value: appKey),
            .init(name: "refresh_token", value: refreshToken),
            .init(name: "scope", value: requestedScopes.joined(separator: " ")),
        ])
        return request
    }
}

/// Explicitly remembered accounts for this application's Dropbox key and access mode.
@_spi(ApplicationOwnership)
public actor DropboxSavedConnection {
    public struct SavedShortcut: Equatable, Sendable, CustomReflectable {
        public let id: UUID
        public let access: DropboxAccess
        public let nickname: String?
        fileprivate let revision: Data
        public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
    }

    private static let keychainLabel = "Traverse Dropbox"
    private static let nicknamePrefix = keychainLabel + " — "

    struct Snapshot: Sendable {
        let item: LoginKeychainItem
        let grant: DropboxSavedGrant
        var shortcut: SavedShortcut {
            .init(id: item.id, access: grant.access, nickname: grant.nickname, revision: item.bindingDigest)
        }
    }

    private struct Record: Codable {
        let version: Int
        let account: Data
        let refreshToken: String
        let allowsNewItems: Bool
        let allowsPersonalFolderCreation: Bool?
        let allowsPersonalFileCreation: Bool?
        let personalFileAccess: DropboxPersonalFileAccess?
        let nickname: String?

        var checkedPersonalFileAccess: DropboxPersonalFileAccess? {
            let legacyAccess: DropboxPersonalFileAccess = allowsPersonalFileCreation == true ? .topLevel : .disabled
            guard let personalFileAccess else { return legacyAccess }
            return personalFileAccess.allowsNewFiles == legacyAccess.allowsNewFiles ? personalFileAccess : nil
        }
    }

    private struct Slot: Sendable {
        let keychain: VersionedLoginKeychainSlot
        var service: String { keychain.service }
        var id: UUID { keychain.id }

        init(_ keychain: VersionedLoginKeychainSlot) { self.keychain = keychain }

        enum Namespace: Sendable {
            case development
            case preview(id: UUID, storage: DevelopmentReviewProfile.Storage)
            case direct

            var prefix: String {
                switch self {
                case .development: "com.respawnstudios.traverse.development.dropbox.v1."
                case .preview(let id, let storage):
                    "com.respawnstudios.traverse.preview.\(storage.rawValue).\(id.uuidString.lowercased()).dropbox.v1."
                case .direct: "com.respawnstudios.traverse.direct.dropbox.v1."
                }
            }
        }

        init(key: String, access: DropboxAccess, namespace: Namespace = .development) {
            let domain = access == .appFolder ? "Traverse Dropbox Keychain v1" : "Traverse Dropbox Personal Keychain v1"
            let digest = Data(SHA256.hash(data: Data((domain + "\0" + key).utf8)))
            let service = namespace.prefix + digest.map { String(format: "%02x", $0) }.joined()
            let bytes = Array(digest)
            let id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
            keychain = VersionedLoginKeychainSlot(service: service, id: id, prefix: digest)
        }

        func validate(_ item: LoginKeychainItem) throws {
            guard keychain.matches(item) else { throw DropboxFailure.savedConnectionUnavailable }
        }

        func readBinding(_ backend: any VersionedLoginKeychainBackend) throws -> LoginKeychainItem? {
            do {
                let item = try backend.readBinding(service: service, id: id)
                try validate(item)
                return item
            } catch RemotePasswordFailure.missing { return nil }
        }

        func write(_ grant: DropboxSavedGrant, replacing prior: LoginKeychainItem?,
                   using backend: any VersionedLoginKeychainBackend) throws -> SavedShortcut {
            if let prior { try validate(prior) }
            let nickname = ConnectionNickname.normalized(grant.nickname)
            var bytes = try JSONEncoder().encode(Record(version: 1, account: grant.account, refreshToken: grant.refreshToken,
                allowsNewItems: grant.allowsNewItems,
                allowsPersonalFolderCreation: grant.allowsPersonalFolderCreation ? true : nil,
                allowsPersonalFileCreation: grant.personalFileAccess.allowsNewFiles ? true : nil,
                personalFileAccess: grant.personalFileAccess == .personalFolders ? .personalFolders : nil,
                nickname: nickname))
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            guard bytes.count <= DropboxSavedConnection.maximumRecordBytes else { throw DropboxFailure.savedConnectionUnavailable }
            let item = keychain.newItem()
            try Task.checkCancellation()
            let label = nickname.map { DropboxSavedConnection.nicknamePrefix + $0 } ?? DropboxSavedConnection.keychainLabel
            try backend.writeVersioned(service: service, item: item, replacing: prior, bytes: bytes, label: label)
            return .init(id: id, access: grant.access, nickname: nickname, revision: item.bindingDigest)
        }
    }

    private static let maximumRecordBytes = 32 << 10
    private let backend: any VersionedLoginKeychainBackend
    private let catalogue: VersionedLoginKeychainCatalogue
    let appKey: String
    let access: DropboxAccess
    private var busy = false

    public static func developmentLoginKeychain(for appKey: String, access: DropboxAccess = .appFolder) throws -> DropboxSavedConnection {
        try DropboxSavedConnection(appKey: appKey, backend: LoginKeychainBackend(), access: access, namespace: .development)
    }

    public static func previewLoginKeychain(for appKey: String, access: DropboxAccess = .appFolder,
                                            profile: UUID, storage: DevelopmentReviewProfile.Storage) throws -> DropboxSavedConnection {
        try DropboxSavedConnection(appKey: appKey, backend: LoginKeychainBackend(), access: access,
                                   namespace: .preview(id: profile, storage: storage))
    }

    public static func directLoginKeychain(for appKey: String, access: DropboxAccess = .appFolder) throws -> DropboxSavedConnection {
        try DropboxSavedConnection(appKey: appKey, backend: LoginKeychainBackend(), access: access, namespace: .direct)
    }

    init(appKey: String, backend: any VersionedLoginKeychainBackend, access: DropboxAccess = .appFolder,
         previewProfile: (id: UUID, storage: DevelopmentReviewProfile.Storage)? = nil) throws {
        let ns: Slot.Namespace = previewProfile.map { .preview(id: $0.id, storage: $0.storage) } ?? .development
        try self.init(appKey: appKey, backend: backend, access: access, namespace: ns)
    }

    private init(appKey: String, backend: any VersionedLoginKeychainBackend, access: DropboxAccess, namespace: Slot.Namespace) throws {
        guard DropboxConsent.validAppKey(appKey) else { throw DropboxFailure.invalidConfiguration }
        self.appKey = appKey
        self.backend = backend
        self.access = access
        catalogue = VersionedLoginKeychainCatalogue(legacy: Slot(key: appKey, access: access, namespace: namespace).keychain)
    }

    public func hasSavedConnection() async throws -> Bool {
        try await perform { backend, slot in try slot.readBinding(backend) != nil }
    }

    /// This observes Keychain attributes without retrieving credential data.
    public func savedShortcut(id: UUID? = nil) async throws -> SavedShortcut? {
        try await perform(id: id) { [access] backend, slot in
            do {
                let metadata = try backend.readMetadata(service: slot.service, id: slot.id)
                try slot.validate(metadata.item)
                return Self.shortcut(metadata.item, label: metadata.label, access: access)
            } catch RemotePasswordFailure.missing { return nil }
        }
    }

    public func savedShortcuts() async throws -> [SavedShortcut] {
        try await performInCatalogue { [access] backend, catalogue in
            try catalogue.metadata(in: backend).map { Self.shortcut($0.item, label: $0.label, access: access) }
        }
    }

    private static func shortcut(_ item: LoginKeychainItem, label: String?, access: DropboxAccess) -> SavedShortcut {
        let nickname = label.flatMap { label -> String? in
            guard label.hasPrefix(Self.nicknamePrefix) else { return nil }
            return ConnectionNickname.normalized(String(label.dropFirst(Self.nicknamePrefix.count)))
        }
        return .init(id: item.id, access: access, nickname: nickname, revision: item.bindingDigest)
    }

    public func forget(matching shortcut: SavedShortcut? = nil) async throws {
        try await perform(id: shortcut?.id) { [access] backend, slot in
            let current = try slot.readBinding(backend)
            if let shortcut {
                guard shortcut.access == access, current?.bindingDigest == shortcut.revision else {
                    throw DropboxFailure.savedConnectionUnavailable
                }
            }
            guard let binding = current else { return }
            try Task.checkCancellation()
            try backend.removeVersioned(service: slot.service, item: binding)
        }
    }

    func remember(_ grant: DropboxSavedGrant, addingConnection: Bool = false) async throws -> SavedShortcut {
        guard grant.appKey == appKey, grant.access == access, grant.account.count == 32,
              access == .appFolder || !grant.allowsNewItems,
              access == .personalDropbox || (!grant.allowsPersonalFolderCreation && !grant.personalFileAccess.allowsNewFiles),
              DropboxSavedGrant.validRefreshToken(grant.refreshToken) else { throw DropboxFailure.savedConnectionUnavailable }
        return try await performInCatalogue { backend, catalogue in
            let slot = try Slot(addingConnection ? catalogue.reserveNewSlot(in: backend) : catalogue.legacy)
            guard try slot.readBinding(backend) == nil else { throw DropboxFailure.savedConnectionExists }
            return try slot.write(grant, replacing: nil, using: backend)
        }
    }

    public func rename(_ shortcut: SavedShortcut, to name: String) async throws -> SavedShortcut {
        guard let name = ConnectionNickname.normalized(name) else { throw DropboxFailure.savedConnectionUnavailable }
        let snapshot = try await load(matching: shortcut)
        return try await updateNickname(snapshot, to: name)
    }

    func load(matching shortcut: SavedShortcut? = nil) async throws -> Snapshot {
        try await perform(id: shortcut?.id) { [appKey, access] backend, slot in
            if let shortcut {
                guard shortcut.access == access, try slot.readBinding(backend)?.bindingDigest == shortcut.revision else {
                    throw DropboxFailure.savedConnectionUnavailable
                }
            }
            let binding: LoginKeychainItem
            var bytes: Data
            do { (binding, bytes) = try backend.readWithBinding(service: slot.service, id: slot.id, matching: shortcut?.revision) }
            catch RemotePasswordFailure.missing { throw DropboxFailure.savedConnectionMissing }
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            try slot.validate(binding)
            guard shortcut.map({ $0.revision == binding.bindingDigest }) != false,
                  (1...Self.maximumRecordBytes).contains(bytes.count),
                  let record = try? JSONDecoder().decode(Record.self, from: bytes), record.version == 1,
                  record.account.count == 32, DropboxSavedGrant.validRefreshToken(record.refreshToken),
                  access == .appFolder || !record.allowsNewItems,
                  let personalFileAccess = record.checkedPersonalFileAccess,
                  access == .personalDropbox || (record.allowsPersonalFolderCreation != true && !personalFileAccess.allowsNewFiles) else {
                throw DropboxFailure.savedConnectionUnavailable
            }
            try Task.checkCancellation()
            return .init(item: binding, grant: .init(appKey: appKey, account: record.account, refreshToken: record.refreshToken,
                allowsNewItems: record.allowsNewItems, access: access,
                allowsPersonalFolderCreation: record.allowsPersonalFolderCreation == true,
                personalFileAccess: personalFileAccess,
                nickname: ConnectionNickname.normalized(record.nickname)))
        }
    }

    @discardableResult func updateNickname(_ observed: Snapshot, to name: String) async throws -> SavedShortcut {
        guard observed.grant.appKey == appKey, observed.grant.access == access else { throw DropboxFailure.savedConnectionUnavailable }
        var grant = observed.grant
        grant.nickname = ConnectionNickname.normalized(name)
        let replacement = grant
        return try await perform(id: observed.item.id) { backend, slot in try slot.write(replacement, replacing: observed.item, using: backend) }
    }

    func requireCurrent(_ saved: Snapshot) async throws {
        try await perform(id: saved.item.id) { backend, slot in
            guard try slot.readBinding(backend)?.bindingDigest == saved.item.bindingDigest else {
                throw DropboxFailure.savedConnectionMissing
            }
        }
    }

    public func requireCurrent(_ shortcut: SavedShortcut) async throws {
        guard shortcut.access == access else { throw DropboxFailure.savedConnectionUnavailable }
        try await perform(id: shortcut.id) { backend, slot in
            guard try slot.readBinding(backend)?.bindingDigest == shortcut.revision else {
                throw DropboxFailure.savedConnectionUnavailable
            }
        }
    }

    private func perform<Value: Sendable>(id: UUID? = nil, _ work: @escaping @Sendable (any VersionedLoginKeychainBackend, Slot) throws -> Value)
        async throws -> Value {
        try await performInCatalogue { backend, catalogue in try work(backend, Slot(catalogue.slot(for: id))) }
    }

    private func performInCatalogue<Value: Sendable>(_ work: @escaping @Sendable (any VersionedLoginKeychainBackend, VersionedLoginKeychainCatalogue) throws -> Value)
        async throws -> Value {
        try Task.checkCancellation()
        guard !busy else { throw DropboxFailure.busy }
        busy = true
        defer { busy = false }
        let worker = Task.detached(priority: .userInitiated) { [backend, catalogue] in
            try Task.checkCancellation()
            do { return try work(backend, catalogue) }
            catch is CancellationError { throw CancellationError() }
            catch let failure as DropboxFailure { throw failure }
            catch { throw DropboxFailure.savedConnectionUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
