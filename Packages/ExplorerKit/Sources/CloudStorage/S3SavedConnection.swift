import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) import ExplorerCore

struct ScalewayProjectScope: Codable, Equatable, Sendable {
    let id: UUID
    let permitsFileCreation: Bool
}

/// Opted-in bucket connections in the login Keychain, scoped by service and profile.
@_spi(ApplicationOwnership)
public actor S3SavedConnection {
    public enum Provider: String, CaseIterable, Sendable {
        case amazon = "amazon-s3"
        case cloudflare = "cloudflare-r2"
        case backblaze = "backblaze-b2"
        case wasabi
        case digitalOcean = "digitalocean-spaces"
        case hetzner = "hetzner-object-storage"
        case scaleway = "scaleway-object-storage"
        case compatible = "compatible-s3"

        public init?(_ service: S3ObjectStorageService) {
            switch service {
            case .amazon: self = .amazon
            case .cloudflare: self = .cloudflare
            case .backblaze: self = .backblaze
            case .wasabi: self = .wasabi
            case .digitalOcean: self = .digitalOcean
            case .hetzner: self = .hetzner
            case .scaleway: self = .scaleway
            case .compatible: self = .compatible
            }
        }

        public var service: S3ObjectStorageService {
            switch self {
            case .amazon: .amazon
            case .cloudflare: .cloudflare
            case .backblaze: .backblaze
            case .wasabi: .wasabi
            case .digitalOcean: .digitalOcean
            case .hetzner: .hetzner
            case .scaleway: .scaleway
            case .compatible: .compatible
            }
        }

        fileprivate func accepts(_ target: S3BucketTarget, forWriting: Bool) -> Bool {
            guard target.service == service else { return false }
            switch self {
            case .amazon: return target.expectedBucketOwner != nil && !target.allowsCloudflareNewFiles
            case .cloudflare: return target.expectedBucketOwner == nil && target.allowsCloudflareNewFiles == forWriting
            default: return !forWriting && target.expectedBucketOwner == nil && !target.allowsCloudflareNewFiles
            }
        }

        fileprivate var label: String { "Traverse " + service.name }
    }

    public struct SavedShortcut: Equatable, Sendable, CustomReflectable {
        public let id: UUID
        public let provider: Provider
        public let nickname: String?
        fileprivate let revision: Data
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    struct Grant: Sendable {
        let target: S3BucketTarget
        let key: S3AccessKey
        var permitsNewObjects = false
        var scalewayProject: ScalewayProjectScope? = nil
    }

    private struct Record: Codable {
        let version: Int
        let bucket: String
        let prefix: String
        let region: String
        let owner: String?
        let endpoint: String?
        let keyID: String
        let secret: String
        let permitsNewObjects: Bool?
        let scalewayProject: ScalewayProjectScope?

        func permitsOpening(as provider: Provider) -> Bool {
            switch version {
            case 1: permitsNewObjects == nil && scalewayProject == nil
            case 2: permitsNewObjects == true && scalewayProject == nil
            case 3: provider == .scaleway && permitsNewObjects == nil && scalewayProject != nil
            default: false
            }
        }
    }

    private static let maximumBytes = 8 << 10
    private let provider: Provider
    private let backend: any VersionedLoginKeychainBackend
    private let catalogue: VersionedLoginKeychainCatalogue
    private var busy = false

    public static func developmentLoginKeychain(for provider: Provider = .amazon) -> S3SavedConnection {
        .init(backend: LoginKeychainBackend(), provider: provider)
    }

    public static func previewLoginKeychain(profile: UUID, storage: DevelopmentReviewProfile.Storage,
                                           for provider: Provider = .amazon) -> S3SavedConnection {
        .init(backend: LoginKeychainBackend(), provider: provider,
            service: "com.respawnstudios.traverse.preview.\(storage.rawValue).\(profile.uuidString.lowercased()).\(provider.rawValue).v1")
    }

    public static func directLoginKeychain(for provider: Provider = .amazon) -> S3SavedConnection {
        .init(backend: LoginKeychainBackend(), provider: provider,
            service: "com.respawnstudios.traverse.direct.\(provider.rawValue).v1")
    }

    init(backend: any VersionedLoginKeychainBackend, provider: Provider = .amazon, service: String? = nil) {
        self.backend = backend
        self.provider = provider
        catalogue = VersionedLoginKeychainCatalogue(legacyService: service ?? "com.respawnstudios.traverse.development.\(provider.rawValue).v1")
    }

    public func savedShortcut() async throws -> SavedShortcut? {
        try await perform { [provider] backend, slot in
            do {
                let metadata = try backend.readMetadata(service: slot.service, id: slot.id)
                guard slot.matches(metadata.item) else { throw S3Failure.savedConnectionUnavailable }
                return Self.shortcut(for: provider, item: metadata.item, label: metadata.label)
            } catch RemotePasswordFailure.missing { return nil }
        }
    }

    public func savedShortcuts() async throws -> [SavedShortcut] {
        try await performInCatalogue { [provider] backend, catalogue in
            try catalogue.metadata(in: backend).map { Self.shortcut(for: provider, item: $0.item, label: $0.label) }
        }
    }

    private static func shortcut(for provider: Provider, item: LoginKeychainItem, label: String?) -> SavedShortcut {
        let prefix = provider.label + " — "
        let nickname = label.flatMap { label in
            label.hasPrefix(prefix) ? ConnectionNickname.normalized(String(label.dropFirst(prefix.count))) : nil
        }
        return .init(id: item.id, provider: provider, nickname: nickname, revision: item.bindingDigest)
    }

    public func matches(_ shortcut: SavedShortcut) async throws -> Bool {
        guard shortcut.provider == provider else { return false }
        return try await perform(id: shortcut.id) { backend, slot in try Self.binding(backend, slot)?.bindingDigest == shortcut.revision }
    }

    public func forget(matching shortcut: SavedShortcut) async throws {
        guard shortcut.provider == provider else { throw S3Failure.savedConnectionMissing }
        try await perform(id: shortcut.id) { backend, slot in
            guard let item = try Self.binding(backend, slot), item.bindingDigest == shortcut.revision
            else { throw S3Failure.savedConnectionMissing }
            try Task.checkCancellation()
            try backend.removeVersioned(service: slot.service, item: item)
        }
    }

    public func rename(_ shortcut: SavedShortcut, to name: String) async throws -> SavedShortcut {
        guard shortcut.provider == provider, let nickname = ConnectionNickname.normalized(name) else { throw S3Failure.savedConnectionMissing }
        return try await perform(id: shortcut.id) { [provider] backend, slot in
            guard let backend = backend as? any LoginKeychainCatalogueBackend,
                  let prior = try Self.binding(backend, slot), prior.bindingDigest == shortcut.revision else {
                throw S3Failure.savedConnectionMissing
            }
            let item = slot.newItem()
            try Task.checkCancellation()
            try backend.relabel(service: slot.service, replacing: prior, with: item, label: provider.label + " — " + nickname)
            return .init(id: item.id, provider: provider, nickname: nickname, revision: item.bindingDigest)
        }
    }

    func remember(_ grant: Grant, nickname: String?, addingConnection: Bool = false) async throws -> SavedShortcut {
        let target = grant.target
        guard provider.accepts(target, forWriting: grant.permitsNewObjects), grant.key.token == nil,
              grant.scalewayProject == nil || provider == .scaleway && !grant.permitsNewObjects
        else { throw S3Failure.savedConnectionUnavailable }
        let nickname = ConnectionNickname.normalized(nickname)
        return try await performInCatalogue { [provider] backend, catalogue in
            let slot = try addingConnection ? catalogue.reserveNewSlot(in: backend) : catalogue.legacy
            guard try Self.binding(backend, slot) == nil else { throw S3Failure.savedConnectionExists }
            let version = grant.scalewayProject == nil ? (grant.permitsNewObjects ? 2 : 1) : 3
            var bytes = try JSONEncoder().encode(Record(version: version, bucket: target.bucket,
                prefix: target.firstPrefix, region: target.region, owner: target.expectedBucketOwner,
                endpoint: target.service.usesCustomEndpoint ? target.address : nil, keyID: grant.key.id, secret: grant.key.secret,
                permitsNewObjects: grant.permitsNewObjects ? true : nil, scalewayProject: grant.scalewayProject))
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            guard bytes.count <= Self.maximumBytes else { throw S3Failure.savedConnectionUnavailable }
            let item = slot.newItem()
            try Task.checkCancellation()
            try backend.writeVersioned(service: slot.service, item: item, replacing: nil, bytes: bytes,
                label: nickname.map { provider.label + " — " + $0 } ?? provider.label)
            return .init(id: item.id, provider: provider, nickname: nickname, revision: item.bindingDigest)
        }
    }

    func load(matching shortcut: SavedShortcut) async throws -> Grant {
        guard shortcut.provider == provider else { throw S3Failure.savedConnectionMissing }
        return try await perform(id: shortcut.id) { [provider] backend, slot in
            let item: LoginKeychainItem
            var bytes: Data
            do { (item, bytes) = try backend.readWithBinding(service: slot.service, id: slot.id, matching: shortcut.revision) }
            catch RemotePasswordFailure.missing { throw S3Failure.savedConnectionMissing }
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            guard slot.matches(item), item.bindingDigest == shortcut.revision else { throw S3Failure.savedConnectionMissing }
            guard (1...Self.maximumBytes).contains(bytes.count),
                  let record = try? JSONDecoder().decode(Record.self, from: bytes),
                  record.permitsOpening(as: provider),
                  let target = try? S3BucketTarget(endpoint: record.endpoint ?? "", bucket: record.bucket, prefix: record.prefix,
                    region: record.region, expectedBucketOwner: record.owner, service: provider.service,
                    allowingCloudflareNewFiles: provider == .cloudflare && record.permitsNewObjects == true),
                  provider.accepts(target, forWriting: record.permitsNewObjects == true),
                  record.endpoint == (target.service.usesCustomEndpoint ? target.address : nil),
                  target.bucket == record.bucket, target.region == record.region,
                  target.firstPrefix.utf8.elementsEqual(record.prefix.utf8),
                  let key = try? S3AccessKey(id: record.keyID, secret: record.secret, sessionToken: "")
            else { throw S3Failure.savedConnectionUnavailable }
            try Task.checkCancellation()
            return Grant(target: target, key: key, permitsNewObjects: record.permitsNewObjects == true,
                         scalewayProject: record.scalewayProject)
        }
    }

    private static func binding(_ backend: any VersionedLoginKeychainBackend, _ slot: VersionedLoginKeychainSlot)
        throws -> LoginKeychainItem? {
        let item: LoginKeychainItem
        do { item = try backend.readBinding(service: slot.service, id: slot.id) }
        catch RemotePasswordFailure.missing { return nil }
        guard slot.matches(item) else { throw S3Failure.savedConnectionUnavailable }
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
        guard !busy else { throw S3Failure.busy }
        busy = true
        defer { busy = false }
        let worker = Task.detached(priority: .userInitiated) { [backend, catalogue] in
            try Task.checkCancellation()
            do { return try work(backend, catalogue) }
            catch is CancellationError { throw CancellationError() }
            catch let failure as S3Failure { throw failure }
            catch { throw S3Failure.savedConnectionUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
