@testable import ArchiveStorage
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

/// Ordinary package tests share one ignored root. Explicit historical packets
/// keep validating their own inputs in the caller; they are not needed here.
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
        let root = base.appendingPathComponent("local-storage-" + UUID().uuidString, isDirectory: true)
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

@Test func cloudAccountCataloguesKeepThreeConnectionsAndRotateOnlyTheSelectedCredential() async throws {
    let keychain = GeneratedLoginKeychain()
    let client = "c9c87055-dffd-43ce-8e35-d7eb706c990c"
    let microsoft = try OneDriveSavedSignIn(clientID: client, backend: keychain)
    let dropbox = try DropboxSavedConnection(appKey: "generatedappkey", backend: keychain)
    let seafile = SeafileSavedConnection(backend: keychain)
    let server = try SeafileServer(address: "https://seafile.example.test/")
    var oneDriveRows: [OneDriveSavedSignIn.SavedShortcut] = []
    var dropboxRows: [DropboxSavedConnection.SavedShortcut] = []
    var seafileRows: [SeafileSavedConnection.SavedShortcut] = []
    for index in 1...3 {
        let account = Data(repeating: UInt8(index), count: 32)
        let name = "Connection \(index)"
        oneDriveRows.append(try await microsoft.remember(.init(account: account, refreshToken: "generated-\(index)",
            allowsChanges: index == 2, nickname: name), addingConnection: index != 1))
        dropboxRows.append(try await dropbox.remember(.init(appKey: "generatedappkey", account: account,
            refreshToken: "generated-\(index)", allowsNewItems: index == 2, nickname: name), addingConnection: index != 1))
        seafileRows.append(try await seafile.remember(.init(server: server, account: "user-\(index)",
            deviceToken: String(repeating: String(index), count: 40), allowsUploads: index == 2, allowsNewItems: index == 2),
            nickname: name, addingConnection: index != 1))
    }
    let coldOneDrive = try OneDriveSavedSignIn(clientID: client, backend: keychain)
    #expect(try await coldOneDrive.savedShortcuts().count == 3)
    #expect(try await dropbox.savedShortcuts().count == 3)
    #expect(try await seafile.savedShortcuts().count == 3)
    #expect(keychain.credentialReadCount == 0)
    let loaded = try await coldOneDrive.load(matching: oneDriveRows[1])
    let rotated = try await coldOneDrive.rotate(loaded, to: "new-generated-token")
    #expect(rotated.id == oneDriveRows[1].id)
    #expect(try await coldOneDrive.load(matching: rotated).grant.allowsChanges)
    await #expect(throws: OneDriveFailure.savedSignInUnavailable) { try await coldOneDrive.forget(matching: oneDriveRows[1]) }
    try await coldOneDrive.forget(matching: rotated)
    #expect(try await coldOneDrive.savedShortcuts().allSatisfy { $0 == oneDriveRows[0] || $0 == oneDriveRows[2] })
    let changedDropbox = try await dropbox.rename(dropboxRows[1], to: "Work")
    #expect(changedDropbox.id == dropboxRows[1].id)
    #expect(try await dropbox.load(matching: changedDropbox).grant.account == Data(repeating: 2, count: 32))
    try await dropbox.forget(matching: changedDropbox)
    #expect(try await dropbox.savedShortcuts().count == 2)
    let changedSeafile = try await seafile.rename(seafileRows[1], to: "Team")
    #expect(changedSeafile.id == seafileRows[1].id)
    #expect(try await seafile.load(matching: changedSeafile).grant.account == "user-2")
    try await seafile.forget(matching: changedSeafile)
    #expect(try await seafile.savedShortcuts().count == 2)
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
