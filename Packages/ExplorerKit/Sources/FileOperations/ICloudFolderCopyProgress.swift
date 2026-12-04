import Darwin
import ExplorerCore
import Foundation

/// Private, read-only review of the recorded prefix of one folder copy.
@_spi(ApplicationOwnership)
public struct ICloudFolderCopyProgressReview: Equatable, Sendable {
    public let id: UUID
    public let destination: URL
    public let recordedCount: Int
    public let plannedCount: Int
}

/// Holds the private record through the current group. It grants no authority over an iCloud item.
@_spi(ApplicationOwnership)
public final class ICloudFolderCopyProgressRecording: Sendable {
    fileprivate let id: UUID
    fileprivate let engine: UUID
    fileprivate let lock: Int32

    fileprivate init(id: UUID, engine: UUID, lock: Int32) {
        self.id = id
        self.engine = engine
        self.lock = lock
    }

    deinit { close(lock) }
}

private struct ICloudFolderCopyManifest: Codable {
    let version: Int
    let origin: URL
    let destination: URL
    let root: EntrySnapshot
    let child: EntrySnapshot
    let volume: PersistentVolumeBinding
    let names: [String]

    func validate() throws {
        try OperationJournal.validateLocation(origin)
        try OperationJournal.validateLocation(destination)
        try volume.validateRepresentation()
        try validateName(destination.lastPathComponent)
        guard version == 1, origin.hasDirectoryPath, destination.hasDirectoryPath,
              OperationJournal.sameURLRepresentation(destination.deletingLastPathComponent(), origin),
              root.isDirectory, child.isDirectory, root.device == volume.device, child.device == volume.device,
              !root.sameObject(as: child), (1...ICloudLocalCopySource.maximumGroupCount).contains(names.count),
              Set(names.map { $0.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")) }).count
                == names.count else { throw FileOperationFailure.recoveryUncertain }
        for name in names {
            try validateName(name)
            guard !name.hasPrefix(".") else { throw FileOperationFailure.recoveryUncertain }
        }
    }

    func matches(_ folder: ICloudTextCopyFolder) -> Bool {
        OperationJournal.sameURLRepresentation(folder.url, folder.rootURL)
            && OperationJournal.sameURLRepresentation(origin, folder.url)
    }

    func member(_ copy: ICloudTextCopyPublication, at index: Int) throws -> ICloudFolderCopyMember {
        guard names.indices.contains(index), !copy.isFolder,
              OperationJournal.sameURLRepresentation(copy.destination, destination.appendingPathComponent(names[index])),
              copy.parent.sameObject(as: child), let contents = copy.contents else {
            throw FileOperationFailure.invalidRequest
        }
        let member = ICloudFolderCopyMember(identity: copy.installed, contents: contents)
        try member.validate(in: self, at: index)
        return member
    }
}

private struct ICloudFolderCopyMember: Codable {
    let identity: EntrySnapshot
    let contents: ICloudPublishedCopyContents

    func validate(in manifest: ICloudFolderCopyManifest, at index: Int) throws {
        guard identity.type == S_IFREG, identity.device == manifest.volume.device,
              (0...TextDocumentValue.maximumBytes).contains(contents.bytes),
              identity.size == off_t(contents.bytes), contents.sha256.count == 32 else {
            throw FileOperationFailure.recoveryUncertain
        }
        if let document = contents.document {
            guard ICloudDocumentData.uploadExtension(manifest.destination.appendingPathComponent(manifest.names[index])) != nil,
                  identity.mode & 0o7777 == 0o600,
                  document.provenanceDigest.map({ $0.count == 32 }) ?? true,
                  document.provenanceLength.map({ (1...4_096).contains($0) }) ?? true,
                  (document.provenanceDigest == nil) == (document.provenanceLength == nil) else {
                throw FileOperationFailure.recoveryUncertain
            }
        }
    }
}

extension RecoverableFileOperations {
    @_spi(ApplicationOwnership)
    public func beginICloudFolderCopyProgress(in folder: ICloudTextCopyFolder, publication: ICloudTextCopyPublication,
        names: [String], first: ICloudTextCopyPublication, retaining access: (any Sendable)? = nil) async throws
        -> ICloudFolderCopyProgressRecording {
        try await beginICloudFolderCopyProgress(in: folder, publication: publication, names: names, first: first,
            retaining: access, admitting: ICloudTextCopyFolder.nativeAdmission)
    }

    internal func beginICloudFolderCopyProgress(in folder: ICloudTextCopyFolder, publication: ICloudTextCopyPublication,
        names: [String], first: ICloudTextCopyPublication, retaining access: (any Sendable)? = nil,
        admitting: @escaping ICloudTextCopyFolder.NativeAdmission) async throws -> ICloudFolderCopyProgressRecording {
        guard folder.engine == continuationSession, publication.isFolder,
              OperationJournal.sameURLRepresentation(folder.url, folder.rootURL),
              OperationJournal.sameURLRepresentation(publication.destination.deletingLastPathComponent(), folder.url) else {
            throw FileOperationFailure.invalidRequest
        }
        return try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            try cancellation.check()
            let root = try folder.openCurrent(admittedBy: admitting)
            let child = try folder.openCopyReviewParent(publication.destination, within: root,
                includingSubfolders: true, admittedBy: admitting)
            guard root.identity.sameObject(as: publication.parent), child.identity.sameObject(as: publication.installed),
                  let volume = try PersistentVolumeBinding.qualified(in: root) else {
                throw FileOperationFailure.destinationChanged
            }
            let manifest = ICloudFolderCopyManifest(version: 1, origin: root.url, destination: child.url,
                root: root.identity, child: child.identity, volume: volume, names: names)
            try manifest.validate()
            let member = try manifest.member(first, at: 0)
            let storage = try self.iCloudProgressStorage(creating: true, outside: root)
            let namespaceLock = try Self.lockICloudProgressFile(".progress-lock", in: storage, bytes: 0, create: true)
            defer { close(namespaceLock) }
            try syncDirectory(storage)
            var retained = 0, active = 0
            for name in try Self.iCloudProgressNames(in: storage, cancellation: cancellation) {
                if PrivateReceiptDirectory.identifier(in: name, prefix: Self.iCloudProgressReceipts.retiredPrefix) != nil {
                    if (try? Self.iCloudProgressReceipts.removeRetired(name, in: storage)) != nil { continue }
                } else {
                    guard PrivateReceiptDirectory.identifier(in: name, prefix: Self.iCloudProgressReceipts.activePrefix) != nil
                        else { throw FileOperationFailure.recoveryUncertain }
                    active += 1
                }
                retained += 1
            }
            guard active < 8, retained < 16 else { throw FileOperationFailure.outOfSpace }
            try cancellation.check()
            let id = UUID(), prepared = Self.iCloudProgressReceipts.retiredPrefix + id.uuidString
            let area = try textCreatePrivateDirectory(parent: storage, name: prepared, owner: id)
            try Self.writeICloudProgress(manifest, named: "manifest.json", in: area)
            try Self.writeICloudProgress(member, named: Self.progressMemberNames[0], in: area)
            let lock = try Self.lockICloudProgressFile(".traverse-text-owner", in: area, bytes: id.uuidString.utf8.count)
            let recording = ICloudFolderCopyProgressRecording(id: id, engine: self.continuationSession, lock: lock)
            try root.validate()
            try child.validate()
            try area.validate()
            try storage.validate()
            try exclusiveRename(from: storage.fd, name: prepared, to: storage.fd,
                name: Self.iCloudProgressReceipts.activePrefix + id.uuidString)
            try syncDirectory(storage)
            let installed = try Self.iCloudProgressReceipts.openActive(id, in: storage)
            guard installed.identity.sameObject(as: area.identity) else { throw FileOperationFailure.recoveryUncertain }
            return recording
        }
    }

    @_spi(ApplicationOwnership)
    public func checkpointICloudFolderCopyProgress(_ recording: ICloudFolderCopyProgressRecording,
                                                   publication: ICloudTextCopyPublication) async throws {
        guard recording.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        try await worker(preventingMaterialization: true) { cancellation in
            try cancellation.check()
            let storage = try self.iCloudProgressStorage()
            let (area, manifest, members) = try Self.readICloudProgress(recording.id, in: storage)
            try Self.requireICloudProgressLock(recording.lock, in: area, bytes: recording.id.uuidString.utf8.count)
            let index = members.count
            let member = try manifest.member(publication, at: index)
            try cancellation.check()
            try Self.writeICloudProgress(member, named: Self.progressMemberNames[index], in: area)
        }
    }

    @_spi(ApplicationOwnership)
    public func finishICloudFolderCopyProgress(_ recording: ICloudFolderCopyProgressRecording) async throws {
        guard recording.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        try await worker(preventingMaterialization: true) { cancellation in
            try cancellation.check()
            let storage = try self.iCloudProgressStorage()
            let namespaceLock = try Self.lockICloudProgressFile(".progress-lock", in: storage, bytes: 0)
            defer { close(namespaceLock) }
            let (area, manifest, members) = try Self.readICloudProgress(recording.id, in: storage)
            try Self.requireICloudProgressLock(recording.lock, in: area, bytes: recording.id.uuidString.utf8.count)
            guard manifest.names.count == members.count else { throw FileOperationFailure.invalidRequest }
            try Self.iCloudProgressReceipts.retire(area, in: storage, id: recording.id)
        }
    }

    /// Listing only consults private storage. An explicit check reopens the provider output.
    @_spi(ApplicationOwnership)
    public func pendingICloudFolderCopyProgress(in folder: ICloudTextCopyFolder) async throws -> [ICloudFolderCopyProgressReview] {
        guard folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        guard OperationJournal.sameURLRepresentation(folder.url, folder.rootURL) else { return [] }
        return try await worker(preventingMaterialization: true) { cancellation in
            let storage: DirectoryAnchor
            do { storage = try self.iCloudProgressStorage() }
            catch FileOperationFailure.notFound { return [] }
            return try Self.iCloudProgressNames(in: storage, cancellation: cancellation).sorted().compactMap { name in
                guard let id = PrivateReceiptDirectory.identifier(in: name, prefix: Self.iCloudProgressReceipts.activePrefix)
                    else { return nil }
                let (_, manifest, members) = try Self.readICloudProgress(id, in: storage)
                guard manifest.matches(folder) else { return nil }
                return Self.iCloudProgressReview(id, manifest, count: members.count)
            }
        }
    }

    @_spi(ApplicationOwnership)
    public func checkICloudFolderCopyProgress(_ review: ICloudFolderCopyProgressReview, in folder: ICloudTextCopyFolder,
        retaining access: (any Sendable)? = nil) async throws -> Int {
        try await checkICloudFolderCopyProgress(review, in: folder, retaining: access, admitting: ICloudTextCopyFolder.nativeAdmission)
    }

    internal func checkICloudFolderCopyProgress(_ review: ICloudFolderCopyProgressReview, in folder: ICloudTextCopyFolder,
        retaining access: (any Sendable)? = nil, admitting: @escaping ICloudTextCopyFolder.NativeAdmission) async throws -> Int {
        guard folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        return try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            let storage = try self.iCloudProgressStorage()
            let area = try Self.iCloudProgressReceipts.openActive(review.id, in: storage)
            let lock = try Self.lockICloudProgressFile(".traverse-text-owner", in: area, bytes: review.id.uuidString.utf8.count)
            defer { close(lock) }
            let (manifest, members) = try Self.readICloudProgress(in: area)
            guard manifest.matches(folder), Self.iCloudProgressReview(review.id, manifest, count: members.count) == review
                else { throw FileOperationFailure.recoveryUncertain }
            try cancellation.check()
            let root = try folder.openCurrent(admittedBy: admitting)
            let child = try folder.openCopyReviewParent(manifest.destination, within: root,
                includingSubfolders: true, admittedBy: admitting)
            let volume = try PersistentVolumeBinding.qualified(in: root)
            var volumes = PersistentVolumeBindings()
            try volumes.insert(manifest.volume)
            guard child.identity.device == root.identity.device,
                  volumes.matches(manifest.root, root.identity, currentVolume: volume),
                  volumes.matches(manifest.child, child.identity, currentVolume: volume) else {
                throw FileOperationFailure.destinationChanged
            }
            var checked: [EntrySnapshot] = []
            for (index, member) in members.enumerated() {
                let name = manifest.names[index]
                try cancellation.check()
                do {
                    let current = try EntrySnapshot(parent: child.fd, name: name)
                    guard volumes.matchesEntireSnapshot(member.identity, current, currentVolume: volume) else { break }
                    try Self.requirePublishedICloudCopyContents(member.contents, at: child.url.appendingPathComponent(name),
                        in: child, expecting: current, cancellation: cancellation)
                    checked.append(current)
                } catch {
                    try cancellation.check()
                    break
                }
            }
            try folder.validate(root, admittedBy: admitting)
            let final = try folder.openCopyReviewParent(manifest.destination, within: root,
                includingSubfolders: true, admittedBy: admitting)
            guard child.identity.sameObject(as: final.identity) else { throw FileOperationFailure.destinationChanged }
            let valid = checked.enumerated().prefix { index, file in
                (try? EntrySnapshot(parent: child.fd, name: manifest.names[index])) == file
            }
            try child.validate()
            try root.validate()
            try cancellation.check()
            return valid.count
        }
    }

    @_spi(ApplicationOwnership)
    public func clearICloudFolderCopyProgress(_ review: ICloudFolderCopyProgressReview,
                                             in folder: ICloudTextCopyFolder) async throws {
        guard folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        try await worker(preventingMaterialization: true) { cancellation in
            try cancellation.check()
            let storage = try self.iCloudProgressStorage()
            let namespaceLock = try Self.lockICloudProgressFile(".progress-lock", in: storage, bytes: 0)
            defer { close(namespaceLock) }
            let area = try Self.iCloudProgressReceipts.openActive(review.id, in: storage)
            let lock = try Self.lockICloudProgressFile(".traverse-text-owner", in: area, bytes: review.id.uuidString.utf8.count)
            defer { close(lock) }
            let (manifest, members) = try Self.readICloudProgress(in: area)
            guard manifest.matches(folder), Self.iCloudProgressReview(review.id, manifest, count: members.count) == review
                else { throw FileOperationFailure.recoveryUncertain }
            try Self.iCloudProgressReceipts.retire(area, in: storage, id: review.id)
        }
    }

    private static let progressMemberNames = (0..<ICloudLocalCopySource.maximumGroupCount).map { "member-\($0).json" }
    private static let iCloudProgressReceipts = PrivateReceiptDirectory(activePrefix: ".icloud-progress-",
        retiredPrefix: ".retired-icloud-progress-", payloadNames: Set(progressMemberNames + ["manifest.json"]),
        maximumPayloadBytes: 16 << 10)

    private func iCloudProgressStorage(creating: Bool = false, outside root: DirectoryAnchor? = nil) throws -> DirectoryAnchor {
        let profile = try DirectoryAnchor(directory.deletingLastPathComponent(), resolve: false)
        try textRequirePrivateDirectory(profile)
        guard !KnownCloudLocation.contains(profile.url), try PersistentVolumeBinding.qualified(in: profile) != nil,
              try profile.url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem != true else {
            throw FileOperationFailure.unsupported
        }
        let name = "icloud-folder-progress"
        if creating {
            guard let root, !profile.contains(root), !root.contains(profile) else {
                throw FileOperationFailure.unsupported
            }
            if mkdirat(profile.fd, name, 0o700) != 0, errno != EEXIST { throw posixFailure() }
            try syncDirectory(profile)
        }
        let storage = try profile.openDescendant(profile.url.appendingPathComponent(name, isDirectory: true))
        try textRequirePrivateDirectory(storage)
        return storage
    }

    private static func iCloudProgressNames(in storage: DirectoryAnchor, cancellation: OperationCancellation) throws -> [String] {
        try GroupedCopyFilesystemEvidence.children(in: storage, cancellation: cancellation, limit: 17)
            .filter { $0 != ".progress-lock" }
    }

    private static func lockICloudProgressFile(_ name: String, in area: DirectoryAnchor, bytes: Int,
                                               create: Bool = false) throws -> Int32 {
        let flags = O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let fd = create ? openat(area.fd, name, flags | O_CREAT, 0o600) : openat(area.fd, name, flags)
        guard fd >= 0 else { throw posixFailure() }
        do {
            try requireICloudProgressLock(fd, in: area, named: name, bytes: bytes)
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw FileOperationFailure.unavailable }
            try requireICloudProgressLock(fd, in: area, named: name, bytes: bytes)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private static func requireICloudProgressLock(_ fd: Int32, in area: DirectoryAnchor,
        named name: String = ".traverse-text-owner", bytes: Int) throws {
        try area.validate()
        try requireNoExtendedACL(fd, failure: .accessDenied)
        var facts = stat()
        guard fstat(fd, &facts) == 0, facts.st_mode == S_IFREG | 0o600, facts.st_uid == geteuid(),
              facts.st_nlink == 1, facts.st_size == off_t(bytes),
              try EntrySnapshot(parent: area.fd, name: name) == EntrySnapshot(facts) else {
            throw FileOperationFailure.recoveryUncertain
        }
    }

    private static func readICloudProgress(_ id: UUID, in storage: DirectoryAnchor) throws
        -> (DirectoryAnchor, ICloudFolderCopyManifest, [ICloudFolderCopyMember]) {
        let area = try iCloudProgressReceipts.openActive(id, in: storage)
        let (manifest, members) = try readICloudProgress(in: area)
        return (area, manifest, members)
    }

    private static func readICloudProgress(in area: DirectoryAnchor) throws -> (ICloudFolderCopyManifest, [ICloudFolderCopyMember]) {
        func read<Value: Decodable>(_ type: Value.Type, _ name: String) throws -> Value {
            try JSONDecoder().decode(type, from: OperationJournal.readPrivateRecord(name: name, anchor: area,
                maximumBytes: iCloudProgressReceipts.maximumPayloadBytes))
        }
        let manifest = try read(ICloudFolderCopyManifest.self, "manifest.json")
        try manifest.validate()
        let names = try OperationJournal.privateDirectoryEntries(in: area, limit: progressMemberNames.count + 6)
        let written = progressMemberNames.filter { names.contains($0) }
        guard !written.isEmpty, written.count <= manifest.names.count,
              written.elementsEqual(progressMemberNames.prefix(written.count)),
              names.allSatisfy({ iCloudProgressReceipts.payloadNames.contains($0) || $0 == ".traverse-text-owner"
                  || PrivateReceiptDirectory.identifier(in: $0, prefix: ".pending-") != nil }) else {
            throw FileOperationFailure.recoveryUncertain
        }
        let members = try written.enumerated().map { index, name in
            let member = try read(ICloudFolderCopyMember.self, name)
            try member.validate(in: manifest, at: index)
            return member
        }
        try area.validate()
        return (manifest, members)
    }

    private static func writeICloudProgress<Value: Encodable>(_ value: Value, named name: String,
                                                               in area: DirectoryAnchor) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= iCloudProgressReceipts.maximumPayloadBytes else { throw FileOperationFailure.invalidRequest }
        try OperationJournal.writeExclusive(data, name: name, anchor: area)
    }

    private static func iCloudProgressReview(_ id: UUID, _ manifest: ICloudFolderCopyManifest,
        count: Int) -> ICloudFolderCopyProgressReview {
        .init(id: id, destination: manifest.destination, recordedCount: count, plannedCount: manifest.names.count)
    }
}
