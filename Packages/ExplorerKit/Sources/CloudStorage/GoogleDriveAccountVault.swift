import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) import ExplorerCore
import Foundation

/// A remembered account is used only by account consent. Its refresh token
/// stays inside LocalStorage and the exact Keychain record.
struct GoogleDriveRememberedAccount: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let account: String
    let refreshToken: String
    let expires: Date?
    let nickname: String?

    init(account: String, refreshToken: String, expires: Date?, nickname: String? = nil) throws {
        guard (1...256).contains(account.utf8.count), account.utf8.allSatisfy({ (33...126).contains($0) }),
              (1...4_096).contains(refreshToken.utf8.count), refreshToken.utf8.allSatisfy({ (33...126).contains($0) }),
              expires.map({ $0.timeIntervalSinceReferenceDate.isFinite }) ?? true else { throw GoogleDriveFailure.authorizationRefused }
        self.account = account
        self.refreshToken = refreshToken
        self.expires = expires
        self.nickname = ConnectionNickname.normalized(nickname)
    }

    var description: String { "<remembered Google Drive account>" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

/// Saved sign-ins share an application/client scope, with one exact Keychain
/// item per Google account. Legacy one-account items remain openable in place.
@_spi(ApplicationOwnership)
public actor GoogleDriveAccountVault {
    public struct SavedShortcut: Equatable, Sendable, CustomReflectable {
        public let id: UUID
        public let nickname: String?
        fileprivate let revision: Data

        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    struct StoredAccount: Sendable {
        let account: GoogleDriveRememberedAccount
        let shortcut: SavedShortcut
    }

    private struct Record: Codable {
        let version: Int
        let clientScope: Data
        let account: GoogleDriveRememberedAccount
    }

    private struct Slot: Sendable {
        let service: String
        let id: UUID
        let prefix: Data
        let isLegacy: Bool

        func accepts(_ item: LoginKeychainItem) -> Bool {
            item.id == id && ((isLegacy && item.bindingDigest == prefix)
                || (item.bindingDigest.count == prefix.count + MemoryLayout<uuid_t>.size && item.bindingDigest.starts(with: prefix)))
        }
    }

    private struct Scope: Sendable {
        let legacy: Slot
        private let service: String

        init(service: String, clientID: String) {
            let prefix = Self.digest(Data((service + "\0" + clientID + "\0" + GoogleDriveAccountConsent.scope).utf8))
            legacy = .init(service: service, id: Self.uuid(prefix), prefix: prefix, isLegacy: true)
            self.service = service + ".accounts." + prefix.map { String(format: "%02x", $0) }.joined()
        }

        func slot(for id: UUID) -> Slot {
            if id == legacy.id { return legacy }
            let prefix = Self.digest(legacy.prefix + Data(id.uuidString.utf8))
            return .init(service: service, id: id, prefix: prefix, isLegacy: false)
        }

        func slot(forAccount account: String) -> Slot {
            slot(for: Self.uuid(Self.digest(legacy.prefix + Data(account.utf8))))
        }

        func shortcuts(using backend: any LoginKeychainCatalogueBackend) throws -> [SavedShortcut] {
            var records = try backend.listMetadata(service: service).compactMap { metadata -> SavedShortcut? in
                let slot = slot(for: metadata.item.id)
                guard !slot.isLegacy, slot.accepts(metadata.item) else { return nil }
                return Self.shortcut(metadata)
            }
            if let old = try metadata(for: legacy, using: backend) { records.append(old) }
            return records.sorted {
                let order = ($0.nickname ?? "").localizedStandardCompare($1.nickname ?? "")
                return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
            }
        }

        func metadata(for slot: Slot, using backend: any LoginKeychainCatalogueBackend) throws -> SavedShortcut? {
            do {
                let value = try backend.readMetadata(service: slot.service, id: slot.id)
                guard slot.accepts(value.item) else { throw GoogleDriveFailure.accountCredentialUnavailable }
                return Self.shortcut(value)
            } catch RemotePasswordFailure.missing { return nil }
        }

        func selection(_ shortcut: SavedShortcut?, using backend: any LoginKeychainCatalogueBackend) throws -> SavedShortcut? {
            if let shortcut {
                guard slot(for: shortcut.id).accepts(.init(id: shortcut.id, bindingDigest: shortcut.revision))
                else { throw GoogleDriveFailure.accountCredentialUnavailable }
                return shortcut
            }
            let saved = try shortcuts(using: backend)
            guard saved.count <= 1 else { throw GoogleDriveFailure.accountCredentialUnavailable }
            return saved.first
        }

        func read(_ slot: Slot, matching revision: Data?, using backend: any LoginKeychainCatalogueBackend)
            throws -> (item: LoginKeychainItem, account: GoogleDriveRememberedAccount)? {
            let item: LoginKeychainItem
            var data: Data
            do { (item, data) = try backend.readWithBinding(service: slot.service, id: slot.id, matching: revision) }
            catch RemotePasswordFailure.missing {
                if revision != nil { throw GoogleDriveFailure.accountCredentialUnavailable }
                return nil
            }
            defer { data.resetBytes(in: 0..<data.count) }
            guard slot.accepts(item), revision.map({ $0 == item.bindingDigest }) != false,
                  (1...8_192).contains(data.count), let record = try? JSONDecoder().decode(Record.self, from: data),
                  record.version == 1, record.clientScope == legacy.prefix,
                  slot.isLegacy || slot.id == self.slot(forAccount: record.account.account).id
            else { throw GoogleDriveFailure.accountCredentialUnavailable }
            return (item, try GoogleDriveRememberedAccount(account: record.account.account, refreshToken: record.account.refreshToken,
                expires: record.account.expires, nickname: record.account.nickname))
        }

        func write(_ account: GoogleDriveRememberedAccount, at slot: Slot, replacing prior: LoginKeychainItem?,
                   using backend: any LoginKeychainCatalogueBackend) throws -> SavedShortcut {
            guard prior.map(slot.accepts) != false, slot.isLegacy || slot.id == self.slot(forAccount: account.account).id
            else { throw GoogleDriveFailure.accountCredentialUnavailable }
            try Task.checkCancellation()
            var data = try JSONEncoder().encode(Record(version: 1, clientScope: legacy.prefix, account: account))
            defer { data.resetBytes(in: 0..<data.count) }
            guard data.count <= 8_192 else { throw GoogleDriveFailure.accountCredentialUnavailable }
            let revision = withUnsafeBytes(of: UUID().uuid) { Data($0) }
            let item = LoginKeychainItem(id: slot.id, bindingDigest: slot.prefix + revision)
            let label = account.nickname.map { Self.nicknamePrefix + $0 } ?? Self.keychainLabel
            try backend.writeVersioned(service: slot.service, item: item, replacing: prior, bytes: data, label: label)
            return .init(id: slot.id, nickname: account.nickname, revision: item.bindingDigest)
        }

        private static let keychainLabel = "Traverse Google Drive"
        private static let nicknamePrefix = keychainLabel + " — "

        private static func shortcut(_ metadata: (item: LoginKeychainItem, label: String?)) -> SavedShortcut {
            let nickname = metadata.label.flatMap { label -> String? in
                guard label.hasPrefix(nicknamePrefix) else { return nil }
                return ConnectionNickname.normalized(String(label.dropFirst(nicknamePrefix.count)))
            }
            return .init(id: metadata.item.id, nickname: nickname, revision: metadata.item.bindingDigest)
        }

        private static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

        private static func uuid(_ digest: Data) -> UUID {
            let bytes = Array(digest.prefix(16))
            return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        }
    }

    private let clientID: String
    private let scope: Scope
    private let backend: any LoginKeychainCatalogueBackend
    private var busy = false

    public static func developmentLoginKeychain(clientID: String) throws -> GoogleDriveAccountVault {
        try .init(clientID: clientID, service: "com.respawnstudios.traverse.development.google-drive.refresh.v1",
            backend: LoginKeychainBackend())
    }

    public static func previewLoginKeychain(clientID: String, profile: UUID) throws -> GoogleDriveAccountVault {
        let service = "com.respawnstudios.traverse.preview.\(profile.uuidString.lowercased()).google-drive.refresh.v1"
        return try .init(clientID: clientID, service: service, backend: LoginKeychainBackend())
    }

    public static func directLoginKeychain(clientID: String) throws -> GoogleDriveAccountVault {
        try .init(clientID: clientID, service: "com.respawnstudios.traverse.direct.google-drive.refresh.v1",
            backend: LoginKeychainBackend())
    }

    init(clientID: String, service: String, backend: any LoginKeychainCatalogueBackend) throws {
        guard GoogleDriveOAuthAttempt.validClientID(clientID) else { throw GoogleDriveFailure.invalidConfiguration }
        self.clientID = clientID
        self.backend = backend
        scope = Scope(service: service, clientID: clientID)
    }

    public func savedShortcuts() async throws -> [SavedShortcut] {
        try await perform { [backend, scope] in try scope.shortcuts(using: backend) }
    }

    public func savedShortcut() async throws -> SavedShortcut? {
        try await perform { [backend, scope] in try scope.selection(nil, using: backend) }
    }

    public func savedShortcut(id: UUID) async throws -> SavedShortcut? {
        try await perform { [backend, scope] in try scope.metadata(for: scope.slot(for: id), using: backend) }
    }

    func rememberedAccount(for client: String, matching shortcut: SavedShortcut? = nil) async throws -> GoogleDriveRememberedAccount? {
        try await rememberedSignIn(for: client, matching: shortcut)?.account
    }

    func rememberedSignIn(for client: String, matching shortcut: SavedShortcut? = nil) async throws -> StoredAccount? {
        try requireClient(client)
        let stored: StoredAccount? = try await perform { [backend, scope] in
            guard let selected = try scope.selection(shortcut, using: backend),
                  let prior = try scope.read(scope.slot(for: selected.id), matching: selected.revision, using: backend)
            else { return nil }
            return .init(account: prior.account, shortcut: selected)
        }
        try Task.checkCancellation()
        return stored
    }

    @discardableResult
    func remember(_ account: GoogleDriveRememberedAccount, for client: String, updating selected: SavedShortcut? = nil)
        async throws -> SavedShortcut {
        try requireClient(client)
        return try await perform { [backend, scope] in
            if let selected {
                let slot = scope.slot(for: selected.id)
                guard let prior = try scope.read(slot, matching: selected.revision, using: backend),
                      prior.account.account == account.account else { throw GoogleDriveFailure.accountChanged }
                let replacement = try GoogleDriveRememberedAccount(account: account.account, refreshToken: account.refreshToken,
                    expires: account.expires, nickname: prior.account.nickname ?? account.nickname)
                return try scope.write(replacement, at: slot, replacing: prior.item, using: backend)
            }
            let slot = scope.slot(forAccount: account.account)
            if let prior = try scope.read(slot, matching: nil, using: backend) {
                guard prior.account == account else { throw GoogleDriveFailure.accountCredentialUnavailable }
                return .init(id: slot.id, nickname: account.nickname, revision: prior.item.bindingDigest)
            }
            // Older builds stored one item per client. Keep that account on
            // its existing shortcut, including its exact reconnect and forget path.
            if let legacy = try scope.metadata(for: scope.legacy, using: backend),
               let prior = try scope.read(scope.legacy, matching: legacy.revision, using: backend),
               prior.account.account == account.account {
                guard prior.account == account else { throw GoogleDriveFailure.accountCredentialUnavailable }
                return legacy
            }
            guard try scope.shortcuts(using: backend).count < 32 else { throw GoogleDriveFailure.accountCredentialUnavailable }
            return try scope.write(account, at: slot, replacing: nil, using: backend)
        }
    }

    func replace(_ expected: GoogleDriveRememberedAccount, with account: GoogleDriveRememberedAccount, for client: String,
                 id: UUID? = nil) async throws {
        try requireClient(client)
        guard expected.account == account.account else { throw GoogleDriveFailure.accountChanged }
        try await perform { [backend, scope] in
            let slot = id.map { scope.slot(for: $0) } ?? scope.slot(forAccount: account.account)
            guard let prior = try scope.read(slot, matching: nil, using: backend), prior.account.account == expected.account,
                  prior.account.refreshToken == expected.refreshToken, prior.account.expires == expected.expires
            else { throw GoogleDriveFailure.accountCredentialUnavailable }
            let updated = try GoogleDriveRememberedAccount(account: account.account, refreshToken: account.refreshToken,
                expires: account.expires, nickname: account.nickname == expected.nickname ? prior.account.nickname : account.nickname)
            if prior.account != updated { _ = try scope.write(updated, at: slot, replacing: prior.item, using: backend) }
        }
    }

    public func rename(_ shortcut: SavedShortcut, to name: String) async throws -> SavedShortcut {
        guard let name = ConnectionNickname.normalized(name) else { throw GoogleDriveFailure.accountCredentialUnavailable }
        return try await perform { [backend, scope] in
            let slot = scope.slot(for: shortcut.id)
            guard let prior = try scope.read(slot, matching: shortcut.revision, using: backend) else {
                throw GoogleDriveFailure.accountCredentialUnavailable
            }
            if prior.account.nickname == name { return shortcut }
            let account = try GoogleDriveRememberedAccount(account: prior.account.account, refreshToken: prior.account.refreshToken,
                expires: prior.account.expires, nickname: name)
            return try scope.write(account, at: slot, replacing: prior.item, using: backend)
        }
    }

    public func forgetAccount(matching shortcut: SavedShortcut? = nil) async throws {
        try await perform { [backend, scope] in
            guard let selected = try scope.selection(shortcut, using: backend) else { return }
            let slot = scope.slot(for: selected.id)
            try Task.checkCancellation()
            try backend.removeVersioned(service: slot.service, item: .init(id: slot.id, bindingDigest: selected.revision))
        }
    }

    private func requireClient(_ client: String) throws {
        guard clientID == client else { throw GoogleDriveFailure.accountChanged }
    }

    private func perform<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard !busy else { throw GoogleDriveFailure.serviceUnavailable }
        busy = true
        defer { busy = false }
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            do { return try body() }
            catch is CancellationError { throw CancellationError() }
            catch let failure as GoogleDriveFailure { throw failure }
            catch { throw GoogleDriveFailure.accountCredentialUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
