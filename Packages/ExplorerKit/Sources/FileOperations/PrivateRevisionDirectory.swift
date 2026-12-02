import Darwin
import Foundation

// Directory access is proved before any source body enters this namespace.
// An inherited ACL is refused; this code never edits any source/existing ACL.
package func textRequirePrivateDirectory(_ anchor: DirectoryAnchor) throws {
    try anchor.validate()
    var facts = stat()
    guard fstat(anchor.fd, &facts) == 0, facts.st_mode & S_IFMT == S_IFDIR,
          facts.st_uid == geteuid(), facts.st_mode & 0o7777 == 0o700 else {
        throw FileOperationFailure.accessDenied
    }
    try requireNoExtendedACL(anchor.fd, failure: .accessDenied)
    try anchor.validate()
}

package func textCreatePrivateDirectory(parent: DirectoryAnchor, name: String, owner: UUID) throws -> DirectoryAnchor {
    try parent.validate(); try validateName(name)
    guard mkdirat(parent.fd, name, 0o700) == 0 else { throw posixFailure() }
    let area = try DirectoryAnchor(parent.url.appendingPathComponent(name), resolve: false)
    try textRequirePrivateDirectory(area)
    guard try GroupedCopyFilesystemEvidence.children(in: area, cancellation: .init(), limit: 1).isEmpty else {
        throw FileOperationFailure.recoveryUncertain
    }
    try OperationJournal.writeExclusive(Data(owner.uuidString.utf8), name: ".traverse-text-owner", anchor: area)
    try textRequirePrivateDirectory(area); try syncDirectory(area); try syncDirectory(parent)
    return area
}

/// Retire one app-owned receipt as a unit before removing its private files.
/// This touches only its owned namespace. The operation result and its public
/// output never participate in this cleanup.
package struct PrivateReceiptDirectory: Sendable {
    let activePrefix: String
    let retiredPrefix: String
    let payloadNames: Set<String>
    let maximumPayloadBytes: Int
    private let emptyDirectoryNames: Set<String>
    private let largerPayload: (name: String, maximumBytes: Int)?
    private static let marker = ".traverse-text-owner"

    package init(activePrefix: String, retiredPrefix: String, payloadNames: Set<String>, maximumPayloadBytes: Int,
                 emptyDirectoryNames: Set<String> = [], largerPayload: (name: String, maximumBytes: Int)? = nil) {
        self.activePrefix = activePrefix
        self.retiredPrefix = retiredPrefix
        self.payloadNames = payloadNames
        self.maximumPayloadBytes = maximumPayloadBytes
        self.emptyDirectoryNames = emptyDirectoryNames
        self.largerPayload = largerPayload
    }

    package static func identifier(in name: String, prefix: String) -> UUID? {
        guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
              name == prefix + id.uuidString else { return nil }
        return id
    }

    package func openActive(_ id: UUID, in directory: DirectoryAnchor) throws -> DirectoryAnchor {
        let area = try directory.openDescendant(directory.url.appendingPathComponent(activePrefix + id.uuidString, isDirectory: true))
        try textRequirePrivateDirectory(area)
        guard try OperationJournal.read(name: Self.marker, anchor: area) == Data(id.uuidString.utf8) else {
            throw FileOperationFailure.recoveryUncertain
        }
        return area
    }

    func readRetiredPayload(_ name: String, for id: UUID, in directory: DirectoryAnchor) throws -> Data? {
        guard payloadNames.contains(name) else { throw FileOperationFailure.invalidRequest }
        let receipt = try directory.openDescendant(directory.url.appendingPathComponent(retiredPrefix + id.uuidString, isDirectory: true))
        try textRequirePrivateDirectory(receipt)
        let expectedOwner = Data(id.uuidString.utf8)
        do {
            guard try OperationJournal.readPrivateRecord(name: Self.marker, anchor: receipt, maximumBytes: expectedOwner.count)
                    == expectedOwner else { throw FileOperationFailure.recoveryUncertain }
        } catch FileOperationFailure.notFound {
            // Cleanup may have removed the marker and every payload before stopping.
            guard try OperationJournal.privateDirectoryEntries(in: receipt, limit: 1).isEmpty else {
                throw FileOperationFailure.recoveryUncertain
            }
            return nil
        }
        let limit = if let largerPayload, largerPayload.name == name { largerPayload.maximumBytes }
            else { maximumPayloadBytes }
        let payload: Data?
        do { payload = try OperationJournal.readPrivateRecord(name: name, anchor: receipt, maximumBytes: limit) }
        catch FileOperationFailure.notFound { payload = nil }
        try receipt.validate()
        return payload
    }

    package func retire(_ receipt: DirectoryAnchor, in directory: DirectoryAnchor, id: UUID,
                beforeRename: () throws -> Void = {}, afterRename: () throws -> Void = {}) throws {
        try textRequirePrivateDirectory(receipt)
        guard try OperationJournal.read(name: Self.marker, anchor: receipt) == Data(id.uuidString.utf8) else {
            throw FileOperationFailure.recoveryUncertain
        }
        let active = activePrefix + id.uuidString, retired = retiredPrefix + id.uuidString
        try directory.validate()
        guard try EntrySnapshot(parent: directory.fd, name: active).sameObject(as: receipt.identity) else {
            throw FileOperationFailure.recoveryUncertain
        }
        try beforeRename()
        try exclusiveRename(from: directory.fd, name: active, to: directory.fd, name: retired)
        try syncDirectory(directory)
        guard try EntrySnapshot(parent: directory.fd, name: retired).sameObject(as: receipt.identity) else {
            throw FileOperationFailure.recoveryUncertain
        }
        try afterRename()
        try removeRetired(retired, in: directory)
    }

    package func removeRetired(_ name: String, in directory: DirectoryAnchor) throws {
        guard let id = Self.identifier(in: name, prefix: retiredPrefix) else { throw FileOperationFailure.invalidRequest }
        let receipt = try directory.openDescendant(directory.url.appendingPathComponent(name, isDirectory: true))
        try textRequirePrivateDirectory(receipt)
        let allowed = payloadNames.union(emptyDirectoryNames).union([Self.marker])
        let names = try GroupedCopyFilesystemEvidence.children(in: receipt, cancellation: .init(), limit: allowed.count + 4)
        guard names.allSatisfy({ allowed.contains($0) || Self.identifier(in: $0, prefix: ".pending-") != nil }),
              try names.isEmpty || OperationJournal.read(name: Self.marker, anchor: receipt) == Data(id.uuidString.utf8) else {
            throw FileOperationFailure.recoveryUncertain
        }
        // Incomplete cleanup keeps its owner marker until all payloads are gone.
        for item in names.filter({ $0 != Self.marker }).sorted() + names.filter({ $0 == Self.marker }) {
            try receipt.validate()
            if emptyDirectoryNames.contains(item) {
                let stage = try receipt.openDescendant(receipt.url.appendingPathComponent(item, isDirectory: true))
                try textRequirePrivateDirectory(stage)
                guard try GroupedCopyFilesystemEvidence.children(in: stage, cancellation: .init(), limit: 1).isEmpty else {
                    throw FileOperationFailure.recoveryUncertain
                }
                try stage.validate()
                guard try EntrySnapshot(parent: receipt.fd, name: item).sameObject(as: stage.identity),
                      unlinkat(receipt.fd, item, AT_REMOVEDIR) == 0 else { throw FileOperationFailure.recoveryUncertain }
                continue
            }
            let limit = if let largerPayload, largerPayload.name == item { largerPayload.maximumBytes }
                else { maximumPayloadBytes }
            var facts = stat()
            guard fstatat(receipt.fd, item, &facts, AT_SYMLINK_NOFOLLOW) == 0,
                  facts.st_mode & S_IFMT == S_IFREG, facts.st_uid == geteuid(),
                  facts.st_nlink == 1, (0...off_t(limit)).contains(facts.st_size),
                  unlinkat(receipt.fd, item, 0) == 0 else { throw FileOperationFailure.recoveryUncertain }
        }
        try directory.validate()
        guard try EntrySnapshot(parent: directory.fd, name: name).sameObject(as: receipt.identity),
              unlinkat(directory.fd, name, AT_REMOVEDIR) == 0 else { throw FileOperationFailure.recoveryUncertain }
        try syncDirectory(directory)
    }
}
