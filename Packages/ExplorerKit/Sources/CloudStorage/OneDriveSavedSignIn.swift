import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) import ExplorerCore
import Foundation

struct OneDriveSavedGrant: Sendable, CustomDebugStringConvertible, CustomReflectable {
    let account: Data
    let refreshToken: String
    let allowsChanges: Bool
    var nickname: String? = nil
    var debugDescription: String { "<saved OneDrive sign-in>" }
    var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    static func validRefreshToken(_ value: String) -> Bool {
        (1...16_384).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    func refreshRequest(clientID: String) -> URLRequest {
        var request = URLRequest(url: OneDriveConsent.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = NativeOAuthPKCE.formBody([
            .init(name: "grant_type", value: "refresh_token"),
            .init(name: "client_id", value: clientID),
            .init(name: "refresh_token", value: refreshToken),
            .init(name: "scope", value: OneDriveConsent.requestedScope(allowsChanges: allowsChanges, remembersSignIn: true)),
        ])
        return request
    }
}

/// Explicitly saved Microsoft consumer connections for this client and profile.
@_spi(ApplicationOwnership)
public actor OneDriveSavedSignIn {
    /// Presentation from the Keychain item's attributes. Opening it still
    /// requires the exact saved credential and a matching personal Drive.
    public struct SavedShortcut: Equatable, Sendable, CustomReflectable {
        public let id: UUID
        public let nickname: String?
        fileprivate let revision: Data
        public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
    }

    private static let keychainLabel = "Traverse OneDrive"
    private static let nicknamePrefix = keychainLabel + " — "

    struct Snapshot: Sendable {
        let item: LoginKeychainItem
        let grant: OneDriveSavedGrant
    }

    private struct Record: Codable {
        let version: Int
        let account: Data
        let refreshToken: String
        let allowsChanges: Bool
        let nickname: String?
    }

    private struct Slot: Sendable {
        let key: VersionedLoginKeychainSlot
        var service: String { key.service }
        var id: UUID { key.id }

        init(_ key: VersionedLoginKeychainSlot) { self.key = key }

        enum Namespace: Sendable {
            case development
            case preview(UUID)
            case direct

            var segment: String {
                switch self {
                case .development: "development"
                case .preview(let profile): "preview." + profile.uuidString.lowercased()
                case .direct: "direct"
                }
            }
        }

        init(clientID: String, namespace: Namespace) {
            let digest = Data(SHA256.hash(data: Data(("Traverse OneDrive Keychain v1\0" + clientID).utf8)))
            let service = "com.respawnstudios.traverse.\(namespace.segment).onedrive.v1." + digest.map { String(format: "%02x", $0) }.joined()
            let bytes = Array(digest)
            let id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
            key = VersionedLoginKeychainSlot(service: service, id: id, prefix: digest)
        }

        func validate(_ item: LoginKeychainItem) throws {
            guard key.matches(item) else { throw OneDriveFailure.savedSignInUnavailable }
        }

        func readBinding(_ backend: any VersionedLoginKeychainBackend) throws -> LoginKeychainItem? {
            do {
                let item = try backend.readBinding(service: service, id: id)
                try validate(item)
                return item
            } catch RemotePasswordFailure.missing { return nil }
        }

        func write(_ grant: OneDriveSavedGrant, replacing prior: LoginKeychainItem?,
                   using backend: any VersionedLoginKeychainBackend) throws -> SavedShortcut {
            if let prior { try validate(prior) }
            guard grant.account.count == 32, OneDriveSavedGrant.validRefreshToken(grant.refreshToken)
            else { throw OneDriveFailure.savedSignInUnavailable }
            let nickname = ConnectionNickname.normalized(grant.nickname)
            var bytes = try JSONEncoder().encode(Record(version: 1, account: grant.account,
                refreshToken: grant.refreshToken, allowsChanges: grant.allowsChanges, nickname: nickname))
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            guard bytes.count <= OneDriveSavedSignIn.maximumRecordBytes else { throw OneDriveFailure.savedSignInUnavailable }
            let item = key.newItem()
            try Task.checkCancellation()
            let label = nickname.map { OneDriveSavedSignIn.nicknamePrefix + $0 } ?? OneDriveSavedSignIn.keychainLabel
            try backend.writeVersioned(service: service, item: item, replacing: prior, bytes: bytes, label: label)
            return .init(id: id, nickname: nickname, revision: item.bindingDigest)
        }
    }

    private static let maximumRecordBytes = 40 << 10
    private let backend: any VersionedLoginKeychainBackend
    private let catalogue: VersionedLoginKeychainCatalogue
    nonisolated let clientID: String
    private var busy = false

    public static func developmentLoginKeychain(for clientID: String) throws -> OneDriveSavedSignIn {
        try OneDriveSavedSignIn(clientID: clientID, namespace: .development, backend: LoginKeychainBackend())
    }

    public static func previewLoginKeychain(for clientID: String, profile: UUID) throws -> OneDriveSavedSignIn {
        try OneDriveSavedSignIn(clientID: clientID, namespace: .preview(profile), backend: LoginKeychainBackend())
    }

    public static func directLoginKeychain(for clientID: String) throws -> OneDriveSavedSignIn {
        try OneDriveSavedSignIn(clientID: clientID, namespace: .direct, backend: LoginKeychainBackend())
    }

    init(clientID: String, previewProfile: UUID? = nil, backend: any VersionedLoginKeychainBackend) throws {
        try self.init(clientID: clientID, namespace: previewProfile.map { .preview($0) } ?? .development, backend: backend)
    }

    private init(clientID: String, namespace: Slot.Namespace, backend: any VersionedLoginKeychainBackend) throws {
        guard OneDriveConsent.validClientID(clientID) else { throw OneDriveFailure.invalidConfiguration }
        self.clientID = clientID.lowercased()
        self.backend = backend
        catalogue = VersionedLoginKeychainCatalogue(legacy: Slot(clientID: self.clientID, namespace: namespace).key)
    }

    public func hasSavedSignIn() async throws -> Bool {
        try await perform { backend, slot in try slot.readBinding(backend) != nil }
    }

    public func savedShortcut(id: UUID? = nil) async throws -> SavedShortcut? {
        try await perform(id: id) { backend, slot in
            do {
                let metadata = try backend.readMetadata(service: slot.service, id: slot.id)
                try slot.validate(metadata.item)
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
        let nickname = label.flatMap { label -> String? in
            guard label.hasPrefix(Self.nicknamePrefix) else { return nil }
            return ConnectionNickname.normalized(String(label.dropFirst(Self.nicknamePrefix.count)))
        }
        return .init(id: item.id, nickname: nickname, revision: item.bindingDigest)
    }

    public func forget(matching shortcut: SavedShortcut? = nil) async throws {
        try await perform(id: shortcut?.id) { backend, slot in
            let current = try slot.readBinding(backend)
            if let shortcut, current?.bindingDigest != shortcut.revision { throw OneDriveFailure.savedSignInUnavailable }
            guard let item = current else { return }
            try Task.checkCancellation()
            try backend.removeVersioned(service: slot.service, item: item)
        }
    }

    @discardableResult public func rename(_ shortcut: SavedShortcut, to name: String) async throws -> SavedShortcut {
        guard let name = ConnectionNickname.normalized(name) else { throw OneDriveFailure.savedSignInUnavailable }
        let observed = try await load(matching: shortcut)
        return try await rotate(observed, to: observed.grant.refreshToken, nickname: name)
    }

    @discardableResult func remember(_ grant: OneDriveSavedGrant, addingConnection: Bool = false) async throws -> SavedShortcut {
        try await performInCatalogue { backend, catalogue in
            let slot = try Slot(addingConnection ? catalogue.reserveNewSlot(in: backend) : catalogue.legacy)
            guard try slot.readBinding(backend) == nil else { throw OneDriveFailure.savedSignInExists }
            return try slot.write(grant, replacing: nil, using: backend)
        }
    }

    func load(matching shortcut: SavedShortcut? = nil) async throws -> Snapshot {
        try await perform(id: shortcut?.id) { backend, slot in
            if let shortcut, try slot.readBinding(backend)?.bindingDigest != shortcut.revision {
                throw OneDriveFailure.savedSignInUnavailable
            }
            let item: LoginKeychainItem
            var bytes: Data
            do { (item, bytes) = try backend.readWithBinding(service: slot.service, id: slot.id, matching: shortcut?.revision) }
            catch RemotePasswordFailure.missing { throw OneDriveFailure.savedSignInMissing }
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            try slot.validate(item)
            guard shortcut.map({ $0.revision == item.bindingDigest }) ?? true, (1...Self.maximumRecordBytes).contains(bytes.count),
                  let record = try? JSONDecoder().decode(Record.self, from: bytes), record.version == 1,
                  record.account.count == 32, OneDriveSavedGrant.validRefreshToken(record.refreshToken) else {
                throw OneDriveFailure.savedSignInUnavailable
            }
            try Task.checkCancellation()
            return .init(item: item, grant: .init(account: record.account, refreshToken: record.refreshToken,
                allowsChanges: record.allowsChanges, nickname: ConnectionNickname.normalized(record.nickname)))
        }
    }

    @discardableResult func rotate(_ observed: Snapshot, to token: String, nickname: String? = nil) async throws -> SavedShortcut {
        let replacement = OneDriveSavedGrant(account: observed.grant.account, refreshToken: token,
            allowsChanges: observed.grant.allowsChanges, nickname: nickname ?? observed.grant.nickname)
        return try await perform(id: observed.item.id) { backend, slot in try slot.write(replacement, replacing: observed.item, using: backend) }
    }

    private func perform<Value: Sendable>(id: UUID? = nil, _ work: @escaping @Sendable (any VersionedLoginKeychainBackend, Slot) throws -> Value)
        async throws -> Value {
        try await performInCatalogue { backend, catalogue in try work(backend, Slot(catalogue.slot(for: id))) }
    }

    private func performInCatalogue<Value: Sendable>(_ work: @escaping @Sendable (any VersionedLoginKeychainBackend, VersionedLoginKeychainCatalogue) throws -> Value)
        async throws -> Value {
        try Task.checkCancellation()
        guard !busy else { throw OneDriveFailure.busy }
        busy = true
        defer { busy = false }
        let worker = Task.detached(priority: .userInitiated) { [backend, catalogue] in
            try Task.checkCancellation()
            do { return try work(backend, catalogue) }
            catch is CancellationError { throw CancellationError() }
            catch let failure as OneDriveFailure { throw failure }
            catch { throw OneDriveFailure.savedSignInUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
