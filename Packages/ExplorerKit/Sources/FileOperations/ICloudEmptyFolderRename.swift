import Darwin
import ExplorerCore
import Foundation

/// The empty directory is observed by its listed identity and exact spelling.
/// Its metadata survives the move. A fresh anchor at the new spelling checks
/// emptiness again without reading any child's contents.
internal struct ICloudEmptyFolderRename: Equatable, Sendable {
    let entry: NativeRenameEntry
    let protection: ICloudRelocationMetadata

    static func nativeAdmission(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: [
            .isUbiquitousItemKey, .ubiquitousItemIsExcludedFromSyncKey, .ubiquitousItemIsSharedKey, .isAliasFileKey, .isPackageKey,
        ])
        return values.isUbiquitousItem == true && values.ubiquitousItemIsExcludedFromSync == false
            && values.ubiquitousItemIsShared == false && values.isAliasFile == false && values.isPackage == false
    }

    static func observe(in parent: DirectoryAnchor, named name: String, matching row: FileEntry? = nil,
                        cancellation: OperationCancellation) throws -> Self {
        let entry = try NativeRenameEntry.observe(parent: parent, name: name)
        guard entry.identity.isDirectory, entry.nameBytes.elementsEqual(name.utf8) else {
            throw FileOperationFailure.sourceChanged
        }
        let url = parent.url.appendingPathComponent(name, isDirectory: true)
        let folder = try parent.openDescendant(url, requiringResident: true)
        let fd = try pin(entry, in: parent)
        defer { close(fd) }
        var facts = stat()
        guard fstat(fd, &facts) == 0, row.map({ $0.matchesListedDirectory(facts) }) ?? true,
              folder.identity == entry.identity else { throw FileOperationFailure.sourceChanged }
        try cancellation.check()
        do {
            guard try checkedDirectoryNames(in: folder, limit: 1, checking: cancellation.check).isEmpty else {
                throw FileOperationFailure.cloudRenameUnsupported
            }
        } catch FileOperationFailure.unsupported { throw FileOperationFailure.cloudRenameUnsupported }
        let protection = try ICloudRelocationMetadata(fd: fd, url: url)
        try folder.validate()
        guard try EntrySnapshot(fd: fd) == entry.identity,
              try NativeRenameEntry.observe(parent: parent, name: name) == entry else {
            throw FileOperationFailure.sourceChanged
        }
        return .init(entry: entry, protection: protection)
    }

    func requireCurrent(in parent: DirectoryAnchor, admitting isEligible: (URL) throws -> Bool,
                        cancellation: OperationCancellation) throws {
        try parent.validate()
        guard try NativeRenameEntry.observe(parent: parent, name: entry.name) == entry else {
            throw FileOperationFailure.sourceChanged
        }
        let url = parent.url.appendingPathComponent(entry.name, isDirectory: true)
        let eligible = try isEligible(url)
        guard try Self.observe(in: parent, named: entry.name, cancellation: cancellation) == self else {
            throw FileOperationFailure.sourceChanged
        }
        guard eligible else { throw FileOperationFailure.cloudRenameUnsupported }
    }

    func preservesFolder(_ previous: Self) -> Bool {
        entry.sameEntry(as: previous.entry) && protection == previous.protection
            && entry.identity.size == previous.entry.identity.size
            && entry.identity.modifiedSeconds == previous.entry.identity.modifiedSeconds
            && entry.identity.modifiedNanos == previous.entry.identity.modifiedNanos
    }

    static func pin(_ entry: NativeRenameEntry, in parent: DirectoryAnchor) throws -> Int32 {
        let fd = openat(parent.fd, entry.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixFailure() }
        do {
            var facts = stat()
            guard fstat(fd, &facts) == 0, EntrySnapshot(facts) == entry.identity,
                  facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else {
                throw FileOperationFailure.sourceChanged
            }
            return fd
        } catch { close(fd); throw error }
    }
}
