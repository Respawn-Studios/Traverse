import CryptoKit
import Foundation
import Security

/// Passwords stay separate from connection preferences, URLs and worker arguments.
@_spi(Qualification) public struct SMBPassword: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let bytes: Data
    public init(_ value: String) throws {
        let bytes = Data(value.utf8)
        guard !bytes.isEmpty, bytes.count <= 4096, !bytes.contains(0) else { throw SMBPasswordFailure.invalidInput }
        self.bytes = bytes
    }
    public var description: String { "<SMB password>" }
    public var debugDescription: String { description }
    /// Used only at the private worker-channel boundary; never for diagnostics.
    public func withUTF8Bytes<T>(_ body: (Data) throws -> T) rethrows -> T { try body(bytes) }
}

@_spi(Qualification) public struct SMBCredentialBinding: Sendable {
    let digest: Data
    public init(host: String, port: UInt16, share: String, account: String, domain: String, interfaceScope: UInt32 = 0) throws {
        guard port > 0, !host.isEmpty, host.utf8.count <= 253,
              host.unicodeScalars.allSatisfy({ $0.isASCII && !CharacterSet.whitespacesAndNewlines.contains($0) }),
              !host.contains(where: { "/\\@%?#".contains($0) }),
              !share.isEmpty, share.utf8.count <= 256, !share.contains(where: { "/\\\0".contains($0) }),
              !account.isEmpty, account.utf8.count <= 256, domain.utf8.count <= 256,
              !account.contains("\0"), !domain.contains("\0"),
              interfaceScope == 0 || host.contains(":") && interfaceScope < 0xffff_fff0 else { throw SMBPasswordFailure.invalidInput }
        // Preserve existing unscoped references exactly; scoped IPv6 additionally
        // binds the interface, preventing reuse on another link-local device.
        var encoded = Data([interfaceScope == 0 ? 1 : 2])
        let fields = [host.lowercased(), String(port), share, account, domain] + (interfaceScope == 0 ? [] : [String(interfaceScope)])
        for field in fields {
            let bytes = Data(field.utf8)
            var count = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of: &count) { encoded.append(contentsOf: $0) }
            encoded.append(bytes)
        }
        digest = Data(SHA256.hash(data: encoded))
    }
}

/// Contains no password. A reference cannot authorize reuse at another endpoint.
@_spi(Qualification) public struct SMBCredentialReference: Sendable, Codable, Equatable {
    public let id: UUID
    let bindingDigest: Data
    public init(binding: SMBCredentialBinding) { id = UUID(); bindingDigest = binding.digest }
}

@_spi(Qualification) public typealias SMBPasswordFailure = RemotePasswordFailure

@_spi(Qualification) public enum RemotePasswordFailure: Error, Sendable, Equatable {
    case invalidInput, bindingMismatch, missing, busy, cancelled, denied, unavailable, invalidRecord
    case keychainStatus(Int32)
}

@_spi(Qualification) public struct SMBPasswordMutation: Sendable {
    /// A cancellation arriving during SecItem cannot undo its completed mutation.
    public let completedAfterCancellation: Bool
}

protocol SMBPasswordBackend: Sendable {
    func read(service: String, reference: SMBCredentialReference) throws -> Data
    func save(service: String, reference: SMBCredentialReference, bytes: Data) throws
    func remove(service: String, reference: SMBCredentialReference) throws
}

/// Deliberately selects the supported file/login Keychain, never a fallback.
struct LoginKeychainItem: Sendable {
    let id: UUID
    let bindingDigest: Data
}

/// Identifies a versioned service slot without reading its credential.
struct VersionedLoginKeychainSlot: Sendable {
    let service: String
    let id: UUID
    private let prefix: Data

    init(_ service: String) {
        self.service = service
        let digest = SHA256.hash(data: Data(service.utf8))
        prefix = Data(digest)
        let bytes = Array(digest)
        id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    init(_ service: String, id: UUID) {
        self.init(service: service, id: id, prefix: Data(SHA256.hash(data: Data((service + "\u{0}" + id.uuidString).utf8))))
    }

    init(service: String, id: UUID, prefix: Data) {
        self.service = service
        self.id = id
        self.prefix = prefix
    }

    func matches(_ item: LoginKeychainItem) -> Bool {
        item.id == id && item.bindingDigest.count == prefix.count + MemoryLayout<uuid_t>.size
            && item.bindingDigest.starts(with: prefix)
    }

    func newItem() -> LoginKeychainItem {
        let revision = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        return LoginKeychainItem(id: id, bindingDigest: prefix + revision)
    }
}

protocol VersionedLoginKeychainBackend: Sendable {
    func readWithBinding(service: String, id: UUID, matching revision: Data?) throws -> (item: LoginKeychainItem, bytes: Data)
    func readBinding(service: String, id: UUID) throws -> LoginKeychainItem
    func readMetadata(service: String, id: UUID) throws -> (item: LoginKeychainItem, label: String?)
    func writeVersioned(service: String, item: LoginKeychainItem, replacing prior: LoginKeychainItem?,
                        bytes: Data, label: String) throws
    func removeVersioned(service: String, item: LoginKeychainItem) throws
}

extension VersionedLoginKeychainBackend {
    func readWithBinding(service: String, id: UUID) throws -> (item: LoginKeychainItem, bytes: Data) {
        try readWithBinding(service: service, id: id, matching: nil)
    }

    func readMetadata(service: String, id: UUID) throws -> (item: LoginKeychainItem, label: String?) {
        (try readBinding(service: service, id: id), nil)
    }
}

protocol LoginKeychainCatalogueBackend: VersionedLoginKeychainBackend {
    func listMetadata(service: String) throws -> [(item: LoginKeychainItem, label: String?)]
    func relabel(service: String, replacing prior: LoginKeychainItem, with item: LoginKeychainItem, label: String) throws
}

extension LoginKeychainCatalogueBackend {
    func relabel(service: String, replacing prior: LoginKeychainItem, with item: LoginKeychainItem, label: String) throws {
        var (_, data) = try readWithBinding(service: service, id: prior.id, matching: prior.bindingDigest)
        defer { data.resetBytes(in: data.indices) }
        try writeVersioned(service: service, item: item, replacing: prior, bytes: data, label: label)
    }
}

/// Keeps the old single slot readable while assigning new connections independent IDs.
struct VersionedLoginKeychainCatalogue: Sendable {
    private static let maximumConnections = 32
    let legacy: VersionedLoginKeychainSlot
    private let service: String

    init(legacyService: String) {
        self.init(legacy: VersionedLoginKeychainSlot(legacyService))
    }

    init(legacy: VersionedLoginKeychainSlot) {
        self.legacy = legacy
        service = legacy.service + ".connections"
    }

    func slot(for id: UUID?) -> VersionedLoginKeychainSlot {
        guard let id, id != legacy.id else { return legacy }
        return VersionedLoginKeychainSlot(service, id: id)
    }

    func metadata(in backend: any VersionedLoginKeychainBackend) throws -> [(item: LoginKeychainItem, label: String?)] {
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

    func reserveNewSlot(in backend: any VersionedLoginKeychainBackend) throws -> VersionedLoginKeychainSlot {
        guard backend is any LoginKeychainCatalogueBackend,
              try metadata(in: backend).count < Self.maximumConnections else { throw RemotePasswordFailure.unavailable }
        let slot = slot(for: UUID())
        guard slot.id != legacy.id else { throw RemotePasswordFailure.unavailable }
        return slot
    }
}

struct LoginKeychainBackend: LoginKeychainCatalogueBackend {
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
    func read(service: String, reference: LoginKeychainItem) throws -> Data {
        var query = query(service, reference)
        query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        try check(SecItemCopyMatching(query as CFDictionary, &result))
        guard let bytes = result as? Data else { throw SMBPasswordFailure.invalidRecord }
        return bytes
    }
    func save(service: String, reference: LoginKeychainItem, bytes: Data, label: String) throws {
        let key = query(service, reference)
        var attributes = key
        attributes[kSecAttrLabel as String] = label
        attributes[kSecValueData as String] = bytes
        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            // The exact binding remains in the predicate. A coincidentally
            // reused UUID at another endpoint must never update that secret.
            let result = SecItemUpdate(key as CFDictionary, [kSecValueData as String: bytes] as CFDictionary)
            if result == errSecItemNotFound { throw SMBPasswordFailure.bindingMismatch }
            try check(result)
        } else { try check(status) }
    }
    func remove(service: String, reference: LoginKeychainItem) throws {
        let result = SecItemDelete(query(service, reference) as CFDictionary)
        if result != errSecItemNotFound { try check(result) }
    }

    /// A saved shortcut includes the revision in the same query as the data request.
    func readWithBinding(service: String, id: UUID, matching revision: Data?) throws -> (item: LoginKeychainItem, bytes: Data) {
        let (item, _, bytes) = try boundSlot(service: service, id: id, includeData: true, matching: revision)
        guard let bytes else { throw RemotePasswordFailure.invalidRecord }
        return (item, bytes)
    }
    func readBinding(service: String, id: UUID) throws -> LoginKeychainItem {
        try readMetadata(service: service, id: id).item
    }
    func readMetadata(service: String, id: UUID) throws -> (item: LoginKeychainItem, label: String?) {
        let (item, label, _) = try boundSlot(service: service, id: id, includeData: false)
        return (item, label)
    }

    func listMetadata(service: String) throws -> [(item: LoginKeychainItem, label: String?)] {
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

    func relabel(service: String, replacing prior: LoginKeychainItem, with item: LoginKeychainItem, label: String) throws {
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
    func writeVersioned(service: String, item: LoginKeychainItem, replacing prior: LoginKeychainItem?, bytes: Data,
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
    func removeVersioned(service: String, item: LoginKeychainItem) throws {
        try check(SecItemDelete(query(service, item) as CFDictionary))
    }

    private func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecItemNotFound: throw SMBPasswordFailure.missing
        case errSecUserCanceled: throw SMBPasswordFailure.cancelled
        case errSecAuthFailed, errSecInteractionNotAllowed: throw SMBPasswordFailure.denied
        case errSecNotAvailable: throw SMBPasswordFailure.unavailable
        default: throw SMBPasswordFailure.keychainStatus(status)
        }
    }
}

private struct SMBLoginKeychainBackend: SMBPasswordBackend {
    private let backend = LoginKeychainBackend()
    private func item(_ reference: SMBCredentialReference) -> LoginKeychainItem { .init(id: reference.id, bindingDigest: reference.bindingDigest) }
    func read(service: String, reference: SMBCredentialReference) throws -> Data { try backend.read(service: service, reference: item(reference)) }
    func save(service: String, reference: SMBCredentialReference, bytes: Data) throws {
        try backend.save(service: service, reference: item(reference), bytes: bytes, label: "Mac Explorer SMB password")
    }
    func remove(service: String, reference: SMBCredentialReference) throws { try backend.remove(service: service, reference: item(reference)) }
}

private struct SMBRefusingQualificationBackend: SMBPasswordBackend {
    let observed: @Sendable () -> Void
    func read(service: String, reference: SMBCredentialReference) throws -> Data { observed(); throw SMBPasswordFailure.unavailable }
    func save(service: String, reference: SMBCredentialReference, bytes: Data) throws { observed(); throw SMBPasswordFailure.unavailable }
    func remove(service: String, reference: SMBCredentialReference) throws { observed(); throw SMBPasswordFailure.unavailable }
}
#if DEBUG
@_spi(Qualification) public struct SMBGeneratedMemoryQualificationCounts: Sendable {
    public let reads: Int, saves: Int, removes: Int, retained: Int
}
/// Per-vault generated credentials only. The backend never calls SecItem and
/// never exposes stored bytes through diagnostics or its counters.
private final class SMBGeneratedMemoryQualificationBackend: SMBPasswordBackend, @unchecked Sendable {
    private struct Key: Hashable { let service: String, id: UUID, binding: Data }
    private let lock = NSLock()
    private var entries: [Key: Data] = [:]
    private var reads = 0, saves = 0, removes = 0
    private func key(_ service: String, _ reference: SMBCredentialReference) -> Key {
        .init(service: service, id: reference.id, binding: reference.bindingDigest)
    }
    var counts: SMBGeneratedMemoryQualificationCounts { lock.withLock {
        .init(reads: reads, saves: saves, removes: removes, retained: entries.count)
    } }
    func read(service: String, reference: SMBCredentialReference) throws -> Data {
        try lock.withLock {
            reads += 1
            guard let value = entries[key(service, reference)] else { throw SMBPasswordFailure.missing }
            return value
        }
    }
    func save(service: String, reference: SMBCredentialReference, bytes: Data) throws {
        try lock.withLock {
            saves += 1
            guard bytes.count > 33, bytes.count <= 4129, bytes.first == 1,
                  bytes.subdata(in: 1..<33) == reference.bindingDigest else { throw SMBPasswordFailure.invalidRecord }
            let selected = key(service, reference)
            guard entries[selected] != nil || entries.count < 8 else { throw SMBPasswordFailure.busy }
            entries[selected] = bytes
        }
    }
    func remove(service: String, reference: SMBCredentialReference) throws {
        lock.withLock { removes += 1; _ = entries.removeValue(forKey: key(service, reference)) }
    }
}
#endif

private final class SMBPasswordRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

/// One serial, off-main Keychain owner with at most eight admitted requests.
/// Cancelled reads never publish a secret. Admitted mutations return their
/// actual result after draining, including a cancellation that arrived late.
@_spi(Qualification) public final class SMBPasswordVault: @unchecked Sendable {
    private let service: String
    private let backend: any SMBPasswordBackend
    #if DEBUG
    private let generatedMemoryBackend: SMBGeneratedMemoryQualificationBackend?
    #endif
    private let queue = DispatchQueue(label: "MacExplorer.SMB.Passwords", qos: .userInitiated)
    private let lock = NSLock()
    private var pending = 0
    var admittedRequestCount: Int { lock.withLock { pending } }

    public static func loginKeychain() -> SMBPasswordVault {
        SMBPasswordVault(service: "local.macexplorer.smb.password.v1", backend: SMBLoginKeychainBackend())
    }
    public static func directLoginKeychain() -> SMBPasswordVault {
        SMBPasswordVault(service: "com.respawnstudios.traverse.direct.smb.password.v1",
                         backend: SMBLoginKeychainBackend())
    }
    public static func generatedQualification(namespace: UUID) -> SMBPasswordVault {
        SMBPasswordVault(service: "MacExplorer.B10.Qualification.\(namespace.uuidString)", backend: SMBLoginKeychainBackend())
    }
    #if DEBUG
    public static func generatedMemoryQualification() -> SMBPasswordVault {
        .init(service: "Traverse.Generated.Memory.SMB.NoKeychain", backend: SMBGeneratedMemoryQualificationBackend())
    }
    public var generatedMemoryQualificationCounts: SMBGeneratedMemoryQualificationCounts? { generatedMemoryBackend?.counts }
    #endif
    public static func refusingQualification(observed: @escaping @Sendable () -> Void) -> SMBPasswordVault {
        .init(service: "Traverse.Generated.Refusing.SMB.NoKeychain", backend: SMBRefusingQualificationBackend(observed: observed))
    }
    init(service: String, backend: any SMBPasswordBackend) {
        self.service = service; self.backend = backend
        #if DEBUG
        generatedMemoryBackend = backend as? SMBGeneratedMemoryQualificationBackend
        #endif
    }

    public func password(_ reference: SMBCredentialReference, binding: SMBCredentialBinding) async throws -> SMBPassword {
        try validate(reference, binding)
        let (password, _) = try await perform(read: true) { [self] in
            let bytes = try backend.read(service: service, reference: reference)
            guard bytes.count > 33, bytes.count <= 4129, bytes.first == 1,
                  bytes.subdata(in: 1..<33) == reference.bindingDigest,
                  let value = String(data: bytes.dropFirst(33), encoding: .utf8) else { throw SMBPasswordFailure.invalidRecord }
            return try SMBPassword(value)
        }
        if Task.isCancelled { throw SMBPasswordFailure.cancelled }
        return password
    }
    public func save(_ password: SMBPassword, reference: SMBCredentialReference, binding: SMBCredentialBinding) async throws -> SMBPasswordMutation {
        try validate(reference, binding)
        let (_, cancelled) = try await perform(read: false) { [self] in
            var bytes = Data([1]); bytes.append(reference.bindingDigest); bytes.append(password.bytes)
            try backend.save(service: service, reference: reference, bytes: bytes)
        }
        return SMBPasswordMutation(completedAfterCancellation: cancelled)
    }
    public func remove(_ reference: SMBCredentialReference, binding: SMBCredentialBinding) async throws -> SMBPasswordMutation {
        try validate(reference, binding)
        return try await removeOwned(reference)
    }
    /// Only the durable preferences coordinator uses this for pending/deleting
    /// claims. The exact service, UUID and binding digest remain in the query;
    /// no host/account reconstruction or broad Keychain search is necessary.
    func removeOwned(_ reference: SMBCredentialReference) async throws -> SMBPasswordMutation {
        guard reference.bindingDigest.count == 32 else { throw SMBPasswordFailure.invalidRecord }
        let (_, cancelled) = try await perform(read: false) { [self] in
            try backend.remove(service: service, reference: reference)
        }
        return SMBPasswordMutation(completedAfterCancellation: cancelled)
    }
    /// Drains previously admitted calls; cancellation never releases their owner early.
    public func drain() async {
        await withCheckedContinuation { continuation in
            lock.withLock { queue.async { continuation.resume() } }
        }
    }
    private func validate(_ reference: SMBCredentialReference, _ binding: SMBCredentialBinding) throws {
        guard reference.bindingDigest.count == 32, reference.bindingDigest == binding.digest else { throw SMBPasswordFailure.bindingMismatch }
    }
    private func perform<T: Sendable>(read: Bool, body: @escaping @Sendable () throws -> T) async throws -> (T, Bool) {
        let request = SMBPasswordRequest()
        return try await withTaskCancellationHandler {
            if Task.isCancelled { request.cancel() }
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                guard pending < 8 else { lock.unlock(); continuation.resume(throwing: SMBPasswordFailure.busy); return }
                pending += 1
                queue.async { [self] in
                    let result: Result<T, Error>
                    if request.isCancelled { result = .failure(SMBPasswordFailure.cancelled) }
                    else { result = Result { try body() } }
                    let cancelled = request.isCancelled
                    lock.withLock { pending -= 1 }
                    if read && cancelled { continuation.resume(throwing: SMBPasswordFailure.cancelled) }
                    else { continuation.resume(with: result.map { ($0, cancelled) }) }
                }
                lock.unlock()
            }
        } onCancel: { request.cancel() }
    }
}
