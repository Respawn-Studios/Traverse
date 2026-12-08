@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import Foundation

struct KoofrRESTCredentials: Codable, Sendable, CustomReflectable {
    let email: String
    let appPassword: String
    let permitsNewFiles: Bool
    let permitsNewFolders: Bool?
    let permitsNewFilesInFolders: Bool?
    let permitsFileCopiesInFolders: Bool?
    let permitsOriginalTextSave: Bool?
    let permitsOriginalTextSaveInFolders: Bool?
    let permitsFileRename: Bool?
    let permitsFileRenameInFolders: Bool?
    let permitsFileMove: Bool?

    var authorization: String { "Basic " + Data((email + ":" + appPassword).utf8).base64EncodedString() }
    var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    static func isEmail(_ value: String) -> Bool {
        (3...254).contains(value.utf8.count) && value.split(separator: "@", omittingEmptySubsequences: false).count == 2
            && value.first != "@" && value.last != "@"
            && value.utf8.allSatisfy { (33...126).contains($0) && $0 != 58 }
    }

    func validate() throws {
        guard Self.isEmail(email), (1...1024).contains(appPassword.utf8.count),
              !appPassword.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { throw KoofrRESTFailure.invalidGrant }
    }
}

/// Keeps independently named, explicitly remembered Koofr API sign-ins.
@_spi(ApplicationOwnership)
public actor KoofrRESTSavedConnection {
    public enum Failure: Error, Equatable, Sendable { case busy, missing, unavailable }

    public struct SavedShortcut: Identifiable, Equatable, Sendable, CustomReflectable {
        public let id: UUID
        public let nickname: String?
        fileprivate let revision: Data
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public struct Reconnected: Sendable {
        public let session: KoofrRESTSession
        public let page: KoofrRESTFolderPage
    }

    private struct Record: Codable, Sendable, CustomReflectable {
        let version: Int
        let account: Data
        let credentials: KoofrRESTCredentials
        var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        func validate() throws {
            guard version == 1, account.count == 32 else { throw Failure.unavailable }
            try credentials.validate()
        }
    }

    enum Namespace: Sendable {
        case development
        case preview(profile: UUID, storage: DevelopmentReviewProfile.Storage)
        case direct

        var service: String {
            switch self {
            case .development: "com.respawnstudios.traverse.development.koofr-rest.v1"
            case .preview(let profile, let storage):
                "com.respawnstudios.traverse.preview.\(storage.rawValue).\(profile.uuidString.lowercased()).koofr-rest.v1"
            case .direct: "com.respawnstudios.traverse.direct.koofr-rest.v1"
            }
        }
    }

    private static let label = "Traverse Koofr API"
    private static let nicknamePrefix = label + " — "
    private static let maximumRecordBytes = 4 << 10
    private let backend: any LoginKeychainCatalogueBackend
    private let catalogue: VersionedLoginKeychainCatalogue
    private var busy = false

    public static func developmentLoginKeychain() -> Self { .init(backend: LoginKeychainBackend()) }
    public static func previewLoginKeychain(profile: UUID, storage: DevelopmentReviewProfile.Storage) -> Self {
        .init(backend: LoginKeychainBackend(), namespace: .preview(profile: profile, storage: storage))
    }
    public static func directLoginKeychain() -> Self {
        .init(backend: LoginKeychainBackend(), namespace: .direct)
    }
    init(backend: any LoginKeychainCatalogueBackend, namespace: Namespace = .development) {
        self.backend = backend
        self.catalogue = VersionedLoginKeychainCatalogue(legacyService: namespace.service)
    }

    /// Sidebar enumeration uses Keychain attributes. Only a selected reconnect reads its password.
    public func savedShortcuts() async throws -> [SavedShortcut] {
        let catalogue = self.catalogue
        return try await perform { backend in
            try catalogue.metadata(in: backend)
                .filter { $0.item.id != catalogue.legacy.id }
                .map { Self.shortcut($0.item, label: $0.label) }
        }
    }

    func remember(_ credentials: KoofrRESTCredentials, account: Data, nickname: String?) async throws -> SavedShortcut {
        let record = Record(version: 1, account: account, credentials: credentials)
        try record.validate()
        let catalogue = self.catalogue
        return try await perform { backend in
            let slot = try catalogue.reserveNewSlot(in: backend)
            let item = slot.newItem()
            let label = ConnectionNickname.normalized(nickname).map { Self.nicknamePrefix + $0 } ?? Self.label
            var bytes = try JSONEncoder().encode(record)
            defer { bytes.resetBytes(in: bytes.indices) }
            guard (1...Self.maximumRecordBytes).contains(bytes.count) else { throw Failure.unavailable }
            try Task.checkCancellation()
            try backend.writeVersioned(service: slot.service, item: item, replacing: nil, bytes: bytes, label: label)
            return Self.shortcut(item, label: label)
        }
    }

    public func rename(_ shortcut: SavedShortcut, to nickname: String) async throws -> SavedShortcut {
        guard let normalized = ConnectionNickname.normalized(nickname) else { throw Failure.unavailable }
        let catalogue = self.catalogue
        return try await perform { backend in
            let slot = try Self.slot(for: shortcut, in: catalogue)
            let prior = try Self.requireBinding(for: shortcut, in: slot, using: backend)
            let item = slot.newItem(), label = Self.nicknamePrefix + normalized
            try Task.checkCancellation()
            try backend.relabel(service: slot.service, replacing: prior, with: item, label: label)
            return Self.shortcut(item, label: label)
        }
    }

    public func forget(matching shortcut: SavedShortcut) async throws {
        let catalogue = self.catalogue
        try await perform { backend in
            let slot = try Self.slot(for: shortcut, in: catalogue)
            let item = try Self.requireBinding(for: shortcut, in: slot, using: backend)
            try Task.checkCancellation()
            try backend.removeVersioned(service: slot.service, item: item)
        }
    }

    public func reconnect(_ shortcut: SavedShortcut) async throws -> Reconnected {
        try await reconnect(shortcut, using: { credentials in
            try KoofrRESTSession(email: credentials.email, appPassword: credentials.appPassword,
                permittingNewFiles: credentials.permitsNewFiles, permittingNewFolders: credentials.permitsNewFolders == true,
                permittingNewFilesInFolders: credentials.permitsNewFilesInFolders == true,
                permittingFileCopiesInFolders: credentials.permitsFileCopiesInFolders == true,
                permittingOriginalTextSave: credentials.permitsOriginalTextSave == true,
                permittingOriginalTextSaveInFolders: credentials.permitsOriginalTextSaveInFolders == true,
                permittingFileRename: credentials.permitsFileRename == true,
                permittingFileRenameInFolders: credentials.permitsFileRenameInFolders == true,
                permittingFileMove: credentials.permitsFileMove == true)
        })
    }

    #if DEBUG
    @_spi(Qualification)
    public func reconnect(_ shortcut: SavedShortcut,
        opening: @MainActor @Sendable (String, String, Bool, Bool, Bool, Bool, Bool, Bool, Bool, Bool, Bool) throws -> KoofrRESTSession)
        async throws -> Reconnected {
        try await reconnect(shortcut, using: { credentials in
            try await opening(credentials.email, credentials.appPassword, credentials.permitsNewFiles,
                credentials.permitsNewFolders == true, credentials.permitsNewFilesInFolders == true,
                credentials.permitsFileCopiesInFolders == true,
                credentials.permitsOriginalTextSave == true, credentials.permitsOriginalTextSaveInFolders == true,
                credentials.permitsFileRename == true, credentials.permitsFileRenameInFolders == true,
                credentials.permitsFileMove == true)
        })
    }
    #endif

    private func reconnect(_ shortcut: SavedShortcut, using open: @Sendable (KoofrRESTCredentials) async throws -> KoofrRESTSession)
        async throws -> Reconnected {
        let catalogue = self.catalogue
        let record: Record = try await perform { backend in
            let slot = try Self.slot(for: shortcut, in: catalogue)
            var (item, bytes) = try backend.readWithBinding(service: slot.service, id: slot.id, matching: shortcut.revision)
            defer { bytes.resetBytes(in: bytes.indices) }
            guard slot.matches(item), item.bindingDigest == shortcut.revision else { throw Failure.missing }
            guard (1...Self.maximumRecordBytes).contains(bytes.count),
                  let record = try? JSONDecoder().decode(Record.self, from: bytes) else { throw Failure.unavailable }
            try record.validate()
            return record
        }
        try Task.checkCancellation()
        let session = try await open(record.credentials)
        do {
            let page = try await session.openSavedRoot(matching: record.account)
            try await perform { backend in
                let slot = try Self.slot(for: shortcut, in: catalogue)
                _ = try Self.requireBinding(for: shortcut, in: slot, using: backend)
            }
            try Task.checkCancellation()
            return Reconnected(session: session, page: page)
        } catch {
            await session.disconnect()
            throw error
        }
    }

    private static func slot(for shortcut: SavedShortcut, in catalogue: VersionedLoginKeychainCatalogue) throws -> VersionedLoginKeychainSlot {
        guard shortcut.id != catalogue.legacy.id else { throw Failure.missing }
        return catalogue.slot(for: shortcut.id)
    }

    private static func requireBinding(for shortcut: SavedShortcut, in slot: VersionedLoginKeychainSlot,
                                       using backend: any VersionedLoginKeychainBackend) throws -> LoginKeychainItem {
        let item = try backend.readBinding(service: slot.service, id: slot.id)
        guard slot.matches(item), item.bindingDigest == shortcut.revision else { throw Failure.missing }
        return item
    }

    private static func shortcut(_ item: LoginKeychainItem, label: String?) -> SavedShortcut {
        let nickname = label.flatMap {
            $0.hasPrefix(nicknamePrefix) ? ConnectionNickname.normalized(String($0.dropFirst(nicknamePrefix.count))) : nil
        }
        return .init(id: item.id, nickname: nickname, revision: item.bindingDigest)
    }

    private func perform<Value: Sendable>(_ work: @escaping @Sendable (any LoginKeychainCatalogueBackend) throws -> Value)
        async throws -> Value {
        try Task.checkCancellation()
        guard !busy else { throw Failure.busy }
        busy = true
        defer { busy = false }
        let worker = Task.detached(priority: .userInitiated) { [backend] in
            try Task.checkCancellation()
            do { return try work(backend) }
            catch is CancellationError { throw CancellationError() }
            catch let failure as Failure { throw failure }
            catch RemotePasswordFailure.missing, RemotePasswordFailure.bindingMismatch { throw Failure.missing }
            catch { throw Failure.unavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
