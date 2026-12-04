@testable import ArchiveStorage
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage

enum LocalStorageTestFixtures {
    static func directory() throws -> URL {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let base = repo.appendingPathComponent(".build/test-fixtures", isDirectory: true)
        guard base.resolvingSymlinksInPath().path == base.path else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try FileManager().createDirectory(at: base, withIntermediateDirectories: true,
                                         attributes: [.posixPermissions: 0o700])
        let root = base.appendingPathComponent("cloud-storage-" + UUID().uuidString, isDirectory: true)
        try FileManager().createDirectory(at: root, withIntermediateDirectories: false,
                                         attributes: [.posixPermissions: 0o700])
        return root
    }
}

final class GeneratedLoginKeychain: LoginKeychainCatalogueBackend, @unchecked Sendable {
    private let lock = NSLock()
    private struct Key: Hashable { let service: String; let id: UUID }
    private var items: [Key: (item: LoginKeychainItem, bytes: Data, label: String)] = [:]
    private var payloadReads = 0
    var credentialReadCount: Int { lock.withLock { payloadReads } }

    func readWithBinding(service: String, id: UUID, matching revision: Data?) throws -> (item: LoginKeychainItem, bytes: Data) {
        try lock.withLock {
            guard let stored = items[.init(service: service, id: id)],
                  revision.map({ $0 == stored.item.bindingDigest }) != false else { throw RemotePasswordFailure.missing }
            payloadReads += 1
            return (stored.item, stored.bytes)
        }
    }

    func readBinding(service: String, id: UUID) throws -> LoginKeychainItem {
        try readMetadata(service: service, id: id).item
    }

    func readMetadata(service: String, id: UUID) throws -> (item: LoginKeychainItem, label: String?) {
        try lock.withLock {
            guard let stored = items[.init(service: service, id: id)] else { throw RemotePasswordFailure.missing }
            return (stored.item, stored.label)
        }
    }

    func listMetadata(service: String) throws -> [(item: LoginKeychainItem, label: String?)] {
        lock.withLock {
            items.compactMap { key, value in
                key.service == service ? (item: value.item, label: value.label) : nil
            }
        }
    }

    func writeVersioned(service: String, item: LoginKeychainItem, replacing prior: LoginKeychainItem?, bytes: Data,
                        label: String) throws {
        try lock.withLock {
            guard items[.init(service: service, id: item.id)]?.item.bindingDigest == prior?.bindingDigest else { throw RemotePasswordFailure.bindingMismatch }
            items[.init(service: service, id: item.id)] = (item, bytes, label)
        }
    }

    func removeVersioned(service: String, item: LoginKeychainItem) throws {
        try lock.withLock {
            guard items[.init(service: service, id: item.id)]?.item.bindingDigest == item.bindingDigest else { throw RemotePasswordFailure.bindingMismatch }
            items[.init(service: service, id: item.id)] = nil
        }
    }
}

enum GeneratedZIP {
    struct Member {
        var name: Data
        var flags: UInt16 = 0x0800
        var method: UInt16 = 0
        var dosDate: UInt16 = 0, dosTime: UInt16 = 0
        var creator: UInt16 = 0x0314
        var mode: UInt16 = 0x8000
        var bytes = Data("generated".utf8)
        var packed: Data?
        var extra = Data()
        var centralExtra: Data?
        var comment = Data()
        init(_ name: String, mode: UInt16 = 0x8000, bytes: Data = Data("generated".utf8)) {
            self.name = Data(name.utf8); self.mode = mode; self.bytes = bytes
        }
    }
    static func le(_ value: UInt64, _ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
    static func put(_ data: inout Data, _ offset: Int, _ value: UInt64, _ count: Int) { data.replaceSubrange(offset..<(offset + count), with: le(value, count)) }
    static func bytes(_ members: [Member], comment: Data = Data(), zip64: Bool = false) -> Data {
        var local = Data(), central = Data()
        for member in members {
            let payload = member.packed ?? member.bytes
            let centralExtra = member.centralExtra ?? member.extra
            var head = Data(repeating: 0, count: 30), entry = Data(repeating: 0, count: 46)
            put(&head, 0, 0x04034b50, 4); put(&head, 4, 20, 2); put(&head, 6, UInt64(member.flags), 2)
            put(&head, 8, UInt64(member.method), 2); put(&head, 14, UInt64(ZIPMetadataParser.crc32(member.bytes)), 4)
            put(&head, 10, UInt64(member.dosTime), 2); put(&head, 12, UInt64(member.dosDate), 2)
            put(&head, 18, UInt64(payload.count), 4); put(&head, 22, UInt64(member.bytes.count), 4)
            put(&head, 26, UInt64(member.name.count), 2); put(&head, 28, UInt64(member.extra.count), 2)
            put(&entry, 0, 0x02014b50, 4); put(&entry, 4, UInt64(member.creator), 2); put(&entry, 6, 20, 2)
            put(&entry, 8, UInt64(member.flags), 2); put(&entry, 10, UInt64(member.method), 2)
            put(&entry, 12, UInt64(member.dosTime), 2); put(&entry, 14, UInt64(member.dosDate), 2)
            put(&entry, 16, UInt64(ZIPMetadataParser.crc32(member.bytes)), 4)
            put(&entry, 20, UInt64(payload.count), 4); put(&entry, 24, UInt64(member.bytes.count), 4)
            put(&entry, 28, UInt64(member.name.count), 2); put(&entry, 30, UInt64(centralExtra.count), 2)
            put(&entry, 32, UInt64(member.comment.count), 2)
            put(&entry, 38, UInt64(member.mode) << 16, 4); put(&entry, 42, UInt64(local.count), 4)
            central += entry; central += member.name; central += centralExtra; central += member.comment
            local += head; local += member.name; local += member.extra; local += payload
        }
        let centralOffset = local.count
        local += central
        if zip64 {
            var record = Data(repeating: 0, count: 56), locator = Data(repeating: 0, count: 20)
            put(&record, 0, 0x06064b50, 4); put(&record, 4, 44, 8); put(&record, 12, 45, 2); put(&record, 14, 45, 2)
            put(&record, 24, UInt64(members.count), 8); put(&record, 32, UInt64(members.count), 8)
            put(&record, 40, UInt64(central.count), 8); put(&record, 48, UInt64(centralOffset), 8)
            put(&locator, 0, 0x07064b50, 4); put(&locator, 8, UInt64(local.count), 8); put(&locator, 16, 1, 4)
            local += record; local += locator
        }
        var end = Data(repeating: 0, count: 22)
        put(&end, 0, 0x06054b50, 4); put(&end, 8, zip64 ? 65_535 : UInt64(members.count), 2)
        put(&end, 10, zip64 ? 65_535 : UInt64(members.count), 2); put(&end, 12, zip64 ? UInt64(UInt32.max) : UInt64(central.count), 4)
        put(&end, 16, zip64 ? UInt64(UInt32.max) : UInt64(centralOffset), 4); put(&end, 20, UInt64(comment.count), 2)
        return local + end + comment
    }
}
