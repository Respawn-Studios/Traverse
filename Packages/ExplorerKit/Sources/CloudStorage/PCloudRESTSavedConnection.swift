@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import Foundation

/// Independent, explicitly remembered pCloud REST sign-ins for Development.
@_spi(ApplicationOwnership)
public actor PCloudRESTSavedConnection {
    public enum Failure: Error, Equatable, Sendable {
        case busy, missing, unavailable
    }

    public struct SavedShortcut: Identifiable, Equatable, Sendable, CustomReflectable {
        public let id: UUID
        public let nickname: String?
        fileprivate let revision: Data

        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public struct Reconnected: Sendable, CustomReflectable {
        public let session: PCloudRESTSession
        public let page: PCloudRESTFolderPage

        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    private struct Snapshot: Sendable, CustomReflectable {
        let item: LoginKeychainItem
        let grant: PCloudRESTGrant
        let permitsCreation: Bool
        let permitsNestedLocalUploads: Bool
        let permitsFileTrash: Bool

        var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    private struct Record: Codable, CustomReflectable {
        let version: Int
        let regionID: UInt64
        let userID: UInt64
        let token: String
        let permitsCreation: Bool?
        let permitsNestedLocalUploads: Bool?
        let permitsFileTrash: Bool?

        init(_ grant: PCloudRESTGrant, permitsCreation: Bool, permitsNestedLocalUploads: Bool, permitsFileTrash: Bool) {
            version = if permitsFileTrash { 4 } else if permitsNestedLocalUploads { 3 } else if permitsCreation { 2 } else { 1 }
            regionID = switch grant.region {
            case .unitedStates: 1
            case .europe: 2
            }
            userID = grant.userID
            token = grant.token
            self.permitsCreation = permitsCreation ? true : nil
            self.permitsNestedLocalUploads = permitsNestedLocalUploads ? true : nil
            self.permitsFileTrash = permitsFileTrash ? true : nil
        }

        private var hasValidPermissions: Bool {
            switch version {
            case 1: permitsCreation == nil && permitsNestedLocalUploads == nil && permitsFileTrash == nil
            case 2: permitsCreation == true && permitsNestedLocalUploads == nil && permitsFileTrash == nil
            case 3: permitsCreation == true && permitsNestedLocalUploads == true && permitsFileTrash == nil
            case 4: permitsFileTrash == true && permitsCreation != false && permitsNestedLocalUploads != false
                && (permitsNestedLocalUploads == nil || permitsCreation == true)
            default: false
            }
        }

        var grant: PCloudRESTGrant? {
            guard hasValidPermissions, userID > 0, PCloudRESTGrant.isValidToken(token) else { return nil }
            let region: PCloudRESTRegion
            switch regionID {
            case 1: region = .unitedStates
            case 2: region = .europe
            default: return nil
            }
            return .init(userID: userID, region: region, token: token)
        }

        var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    enum Namespace: Sendable {
        case development
        case preview(profile: UUID, storage: DevelopmentReviewProfile.Storage)
        case direct

        var service: String {
            switch self {
            case .development: "com.respawnstudios.traverse.development.pcloud-rest.v1"
            case .preview(let profile, let storage):
                "com.respawnstudios.traverse.preview.\(storage.rawValue).\(profile.uuidString.lowercased()).pcloud-rest.v1"
            case .direct: "com.respawnstudios.traverse.direct.pcloud-rest.v1"
            }
        }
    }

    private static let label = "Traverse pCloud API"
    private static let nicknamePrefix = label + " — "
    private static let maximumRecordBytes = 2 << 10

    private let backend: any LoginKeychainCatalogueBackend
    private let catalogue: VersionedLoginKeychainCatalogue
    private var busy = false

    public static func developmentLoginKeychain() -> PCloudRESTSavedConnection {
        .init(backend: LoginKeychainBackend())
    }

    public static func previewLoginKeychain(profile: UUID, storage: DevelopmentReviewProfile.Storage) -> PCloudRESTSavedConnection {
        .init(backend: LoginKeychainBackend(), namespace: .preview(profile: profile, storage: storage))
    }

    public static func directLoginKeychain() -> PCloudRESTSavedConnection {
        .init(backend: LoginKeychainBackend(), namespace: .direct)
    }

    init(backend: any LoginKeychainCatalogueBackend, namespace: Namespace = .development) {
        self.backend = backend
        self.catalogue = VersionedLoginKeychainCatalogue(legacyService: namespace.service)
    }

    /// Load display attributes only. OAuth credentials are read on explicit reconnect.
    public func savedShortcuts() async throws -> [SavedShortcut] {
        let catalogue = self.catalogue
        return try await perform { backend in
            try catalogue.metadata(in: backend)
                .filter { $0.item.id != catalogue.legacy.id }
                .map { Self.shortcut($0.item, label: $0.label) }
        }
    }

    func remember(_ grant: PCloudRESTGrant, nickname: String?, permitsCreation: Bool = false,
                  permitsNestedLocalUploads: Bool = false, permitsFileTrash: Bool = false) async throws -> SavedShortcut {
        guard grant.userID > 0, PCloudRESTGrant.isValidToken(grant.token), !permitsNestedLocalUploads || permitsCreation
        else { throw Failure.unavailable }
        let name = ConnectionNickname.normalized(nickname)
        let catalogue = self.catalogue
        return try await perform { backend in
            let slot = try catalogue.reserveNewSlot(in: backend)
            var bytes = try JSONEncoder().encode(Record(grant, permitsCreation: permitsCreation,
                permitsNestedLocalUploads: permitsNestedLocalUploads, permitsFileTrash: permitsFileTrash))
            defer { bytes.resetBytes(in: bytes.indices) }
            guard (1...Self.maximumRecordBytes).contains(bytes.count) else { throw Failure.unavailable }
            let item = slot.newItem(), label = name.map { Self.nicknamePrefix + $0 } ?? Self.label
            try Task.checkCancellation()
            try backend.writeVersioned(service: slot.service, item: item, replacing: nil, bytes: bytes, label: label)
            return Self.shortcut(item, label: label)
        }
    }

    @discardableResult
    public func rename(_ shortcut: SavedShortcut, to nickname: String) async throws -> SavedShortcut {
        guard let name = ConnectionNickname.normalized(nickname) else { throw Failure.unavailable }
        let catalogue = self.catalogue
        return try await perform { backend in
            let slot = try Self.slot(for: shortcut.id, in: catalogue)
            let prior = try Self.requireBinding(in: slot, revision: shortcut.revision, using: backend)
            let item = slot.newItem(), label = Self.nicknamePrefix + name
            try Task.checkCancellation()
            try backend.relabel(service: slot.service, replacing: prior, with: item, label: label)
            return Self.shortcut(item, label: label)
        }
    }

    /// Remove only this exact local revision. The provider grant is untouched.
    public func forget(matching shortcut: SavedShortcut) async throws {
        let catalogue = self.catalogue
        try await perform { backend in
            let slot = try Self.slot(for: shortcut.id, in: catalogue)
            let item = try Self.requireBinding(in: slot, revision: shortcut.revision, using: backend)
            try Task.checkCancellation()
            try backend.removeVersioned(service: slot.service, item: item)
        }
    }

    public func reconnect(_ shortcut: SavedShortcut) async throws -> Reconnected {
        try await reconnect(shortcut) { saved in
            try PCloudRESTSession(grant: saved.grant, allowingFolderCreation: saved.permitsCreation,
                allowingFileUpload: saved.permitsCreation, allowingNestedLocalUploads: saved.permitsNestedLocalUploads,
                allowingFileTrash: saved.permitsFileTrash)
        }
    }

    #if DEBUG
    @_spi(Qualification)
    public func reconnect(_ shortcut: SavedShortcut,
                          generatedRequest: @escaping @Sendable (URLRequest, Int) async throws -> (Int, Data))
        async throws -> Reconnected {
        try await reconnect(shortcut) { saved in
            try PCloudRESTSession(grant: saved.grant, allowingFolderCreation: saved.permitsCreation,
                allowingFileUpload: saved.permitsCreation, allowingNestedLocalUploads: saved.permitsNestedLocalUploads,
                allowingFileTrash: saved.permitsFileTrash, generatedRequest: generatedRequest)
        }
    }
    #endif

    private func reconnect(_ shortcut: SavedShortcut,
                           opening sessionFactory: @Sendable (Snapshot) throws -> PCloudRESTSession)
        async throws -> Reconnected {
        let observed = try await load(matching: shortcut)
        try Task.checkCancellation()
        let session = try sessionFactory(observed)
        do {
            // openSavedRoot verifies userinfo and the root at the recorded regional origin.
            let page = try await session.openSavedRoot(permittingCreation: observed.permitsCreation,
                permittingNestedLocalUploads: observed.permitsNestedLocalUploads, permittingFileTrash: observed.permitsFileTrash)
            let catalogue = self.catalogue
            try await perform { backend in
                let slot = try Self.slot(for: observed.item.id, in: catalogue)
                _ = try Self.requireBinding(in: slot, revision: observed.item.bindingDigest, using: backend)
            }
            try Task.checkCancellation()
            return Reconnected(session: session, page: page)
        } catch {
            await session.disconnect()
            throw error
        }
    }

    private func load(matching shortcut: SavedShortcut) async throws -> Snapshot {
        let catalogue = self.catalogue
        return try await perform { backend in
            let slot = try Self.slot(for: shortcut.id, in: catalogue)
            var (item, bytes) = try backend.readWithBinding(service: slot.service, id: slot.id, matching: shortcut.revision)
            defer { bytes.resetBytes(in: bytes.indices) }
            guard slot.matches(item), item.bindingDigest == shortcut.revision else { throw Failure.missing }
            guard (1...Self.maximumRecordBytes).contains(bytes.count),
                  let record = try? JSONDecoder().decode(Record.self, from: bytes),
                  let grant = record.grant else { throw Failure.unavailable }
            try Task.checkCancellation()
            return Snapshot(item: item, grant: grant, permitsCreation: record.permitsCreation == true,
                            permitsNestedLocalUploads: record.permitsNestedLocalUploads == true,
                            permitsFileTrash: record.permitsFileTrash == true)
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
        // The Security framework can block. Drain the worker before admitting another call.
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
