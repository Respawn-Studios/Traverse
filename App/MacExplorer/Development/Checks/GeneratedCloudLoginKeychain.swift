#if DEBUG
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import NetworkStorage

final class GeneratedCloudLoginKeychain: LoginKeychainCatalogueBackend, @unchecked Sendable {
    private struct Key: Hashable { let service: String; let id: UUID }
    private struct Entry { let item: LoginKeychainItem; let bytes: Data; let label: String }
    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]

    func objectStorageVault(for provider: S3SavedConnection.Provider) -> S3SavedConnection {
        S3SavedConnection(backend: self, provider: provider)
    }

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
