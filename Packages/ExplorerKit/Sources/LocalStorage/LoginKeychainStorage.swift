import CryptoKit
import Foundation
import Security

@_spi(Qualification) public enum RemotePasswordFailure: Error, Sendable, Equatable {
    case invalidInput, bindingMismatch, missing, busy, cancelled, denied, unavailable, invalidRecord
    case keychainStatus(Int32)
}

/// Deliberately selects the supported file/login Keychain, never a fallback.
package struct LoginKeychainItem: Sendable {
    package let id: UUID
    package let bindingDigest: Data
    package init(id: UUID, bindingDigest: Data) { self.id = id; self.bindingDigest = bindingDigest }
}

/// Identifies a versioned service slot without reading its credential.
package struct VersionedLoginKeychainSlot: Sendable {
    package let service: String
    package let id: UUID
    private let prefix: Data

    package init(_ service: String) {
        self.service = service
        let digest = SHA256.hash(data: Data(service.utf8))
        prefix = Data(digest)
        let bytes = Array(digest)
        id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    package init(_ service: String, id: UUID) {
        self.init(service: service, id: id, prefix: Data(SHA256.hash(data: Data((service + "\u{0}" + id.uuidString).utf8))))
    }

    package init(service: String, id: UUID, prefix: Data) {
        self.service = service
        self.id = id
        self.prefix = prefix
    }

    package func matches(_ item: LoginKeychainItem) -> Bool {
        item.id == id && item.bindingDigest.count == prefix.count + MemoryLayout<uuid_t>.size
            && item.bindingDigest.starts(with: prefix)
    }

    package func newItem() -> LoginKeychainItem {
        let revision = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        return LoginKeychainItem(id: id, bindingDigest: prefix + revision)
    }
}

package protocol VersionedLoginKeychainBackend: Sendable {
    func readWithBinding(service: String, id: UUID, matching revision: Data?) throws -> (item: LoginKeychainItem, bytes: Data)
    func readBinding(service: String, id: UUID) throws -> LoginKeychainItem
    func readMetadata(service: String, id: UUID) throws -> (item: LoginKeychainItem, label: String?)
    func writeVersioned(service: String, item: LoginKeychainItem, replacing prior: LoginKeychainItem?,
                        bytes: Data, label: String) throws
    func removeVersioned(service: String, item: LoginKeychainItem) throws
}

package extension VersionedLoginKeychainBackend {
    func readWithBinding(service: String, id: UUID) throws -> (item: LoginKeychainItem, bytes: Data) {
        try readWithBinding(service: service, id: id, matching: nil)
    }

    func readMetadata(service: String, id: UUID) throws -> (item: LoginKeychainItem, label: String?) {
        (try readBinding(service: service, id: id), nil)
    }
}

package protocol LoginKeychainCatalogueBackend: VersionedLoginKeychainBackend {
    func listMetadata(service: String) throws -> [(item: LoginKeychainItem, label: String?)]
    func relabel(service: String, replacing prior: LoginKeychainItem, with item: LoginKeychainItem, label: String) throws
}

package extension LoginKeychainCatalogueBackend {
    func relabel(service: String, replacing prior: LoginKeychainItem, with item: LoginKeychainItem, label: String) throws {
        var (_, data) = try readWithBinding(service: service, id: prior.id, matching: prior.bindingDigest)
        defer { data.resetBytes(in: data.indices) }
        try writeVersioned(service: service, item: item, replacing: prior, bytes: data, label: label)
    }
}

/// Keeps the old single slot readable while assigning new connections independent IDs.
package struct VersionedLoginKeychainCatalogue: Sendable {
    private static let maximumConnections = 32
    package let legacy: VersionedLoginKeychainSlot
    private let service: String

    package init(legacyService: String) {
        self.init(legacy: VersionedLoginKeychainSlot(legacyService))
    }

    package init(legacy: VersionedLoginKeychainSlot) {
        self.legacy = legacy
        service = legacy.service + ".connections"
    }

    package func slot(for id: UUID?) -> VersionedLoginKeychainSlot {
        guard let id, id != legacy.id else { return legacy }
        return VersionedLoginKeychainSlot(service, id: id)
    }

    package func metadata(in backend: any VersionedLoginKeychainBackend) throws -> [(item: LoginKeychainItem, label: String?)] {
        var records: [(item: LoginKeychainItem, label: String?)] = []
        do {
            let entry = try backend.readMetadata(service: legacy.service, id: legacy.id)
            guard legacy.matches(entry.item) else { throw RemotePasswordFailure.invalidRecord }
            records.append(entry)
        } catch RemotePasswordFailure.missing { }
        if let backend = backend as? any LoginKeychainCatalogueBackend {
            records += try backend.listMetadata(service: service).filter { entry in
                entry.item.id != legacy.id && slot(for: entry.item.id).matches(entry.item)
            }.sorted { $0.item.id.uuidString < $1.item.id.uuidString }
        }
        return records
    }

    package func reserveNewSlot(in backend: any VersionedLoginKeychainBackend) throws -> VersionedLoginKeychainSlot {
        guard backend is any LoginKeychainCatalogueBackend,
              try metadata(in: backend).count < Self.maximumConnections else { throw RemotePasswordFailure.unavailable }
        let slot = slot(for: UUID())
        guard slot.id != legacy.id else { throw RemotePasswordFailure.unavailable }
        return slot
    }
}

package struct LoginKeychainBackend: LoginKeychainCatalogueBackend {
    package init() {}
    private func slot(_ service: String, _ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: id.uuidString,
         kSecUseDataProtectionKeychain as String: false]
    }
    private func query(_ service: String, _ reference: LoginKeychainItem) -> [String: Any] {
        var key = slot(service, reference.id)
        key[kSecAttrGeneric as String] = reference.bindingDigest
        return key
    }
    package func read(service: String, reference: LoginKeychainItem) throws -> Data {
        var query = query(service, reference)
        query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        try check(SecItemCopyMatching(query as CFDictionary, &result))
        guard let bytes = result as? Data else { throw RemotePasswordFailure.invalidRecord }
        return bytes
    }
    package func save(service: String, reference: LoginKeychainItem, bytes: Data, label: String) throws {
        let key = query(service, reference)
        var attributes = key
        attributes[kSecAttrLabel as String] = label
        attributes[kSecValueData as String] = bytes
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            // The exact binding remains in the predicate. A coincidentally
            // reused UUID at another endpoint must never update that secret.
            let result = SecItemUpdate(key as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
            if result == errSecItemNotFound { throw RemotePasswordFailure.bindingMismatch }
            try check(result)
        } else { try check(status) }
    }
    package func remove(service: String, reference: LoginKeychainItem) throws {
        let result = SecItemDelete(query(service, reference) as CFDictionary)
        if result != errSecItemNotFound { try check(result) }
    }

    /// A saved shortcut includes the revision in the same query as the data request.
    package func readWithBinding(service: String, id: UUID, matching revision: Data?) throws -> (item: LoginKeychainItem, bytes: Data) {
        let (item, _, bytes) = try boundSlot(service: service, id: id, includeData: true, matching: revision)
        guard let bytes else { throw RemotePasswordFailure.invalidRecord }
        return (item, bytes)
    }
    package func readBinding(service: String, id: UUID) throws -> LoginKeychainItem {
        try readMetadata(service: service, id: id).item
    }
    package func readMetadata(service: String, id: UUID) throws -> (item: LoginKeychainItem, label: String?) {
        let (item, label, _) = try boundSlot(service: service, id: id, includeData: false)
        return (item, label)
    }

    package func listMetadata(service: String) throws -> [(item: LoginKeychainItem, label: String?)] {
        let key: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecUseDataProtectionKeychain as String: false, kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(key as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        try check(status)
        guard let items = result as? [[String: Any]], items.count <= 64 else { throw RemotePasswordFailure.invalidRecord }
        return items.compactMap { attributes in
            guard let account = attributes[kSecAttrAccount as String] as? String, let id = UUID(uuidString: account),
                  let binding = attributes[kSecAttrGeneric as String] as? Data else { return nil }
            return (.init(id: id, bindingDigest: binding), attributes[kSecAttrLabel as String] as? String)
        }
    }

    package func relabel(service: String, replacing prior: LoginKeychainItem, with item: LoginKeychainItem, label: String) throws {
        guard prior.id == item.id else { throw RemotePasswordFailure.bindingMismatch }
        try check(SecItemUpdate(query(service, prior) as CFDictionary,
            [kSecAttrGeneric as String: item.bindingDigest, kSecAttrLabel as String: label] as CFDictionary))
    }
    private func boundSlot(service: String, id: UUID, includeData: Bool, matching revision: Data? = nil)
        throws -> (LoginKeychainItem, String?, Data?) {
        var key = slot(service, id)
        if let revision { key[kSecAttrGeneric as String] = revision }
        key[kSecReturnAttributes as String] = true
        if includeData { key[kSecReturnData as String] = true }
        key[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        try check(SecItemCopyMatching(key as CFDictionary, &result))
        guard let attributes = result as? [String: Any], let binding = attributes[kSecAttrGeneric as String] as? Data else {
            throw RemotePasswordFailure.invalidRecord
        }
        guard revision.map({ $0 == binding }) != false else { throw RemotePasswordFailure.bindingMismatch }
        return (.init(id: id, bindingDigest: binding), attributes[kSecAttrLabel as String] as? String,
                attributes[kSecValueData as String] as? Data)
    }
    package func writeVersioned(service: String, item: LoginKeychainItem, replacing prior: LoginKeychainItem?, bytes: Data,
                        label: String) throws {
        if let prior {
            guard prior.id == item.id else { throw RemotePasswordFailure.bindingMismatch }
            let updates: [String: Any] = [kSecValueData as String: bytes, kSecAttrGeneric as String: item.bindingDigest,
                                           kSecAttrLabel as String: label]
            try check(SecItemUpdate(query(service, prior) as CFDictionary, updates as CFDictionary))
        } else {
            var attributes = query(service, item)
            attributes[kSecAttrLabel as String] = label
            attributes[kSecValueData as String] = bytes
            try check(SecItemAdd(attributes as CFDictionary, nil))
        }
    }
    package func removeVersioned(service: String, item: LoginKeychainItem) throws {
        try check(SecItemDelete(query(service, item) as CFDictionary))
    }

    private func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecItemNotFound: throw RemotePasswordFailure.missing
        case errSecUserCanceled: throw RemotePasswordFailure.cancelled
        case errSecAuthFailed, errSecInteractionNotAllowed: throw RemotePasswordFailure.denied
        case errSecNotAvailable: throw RemotePasswordFailure.unavailable
        default: throw RemotePasswordFailure.keychainStatus(status)
        }
    }
}

