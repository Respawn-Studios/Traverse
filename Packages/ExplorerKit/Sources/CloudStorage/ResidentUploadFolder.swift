import Darwin
import ExplorerCore
import FileOperations
import Foundation

/// A bounded inventory of one explicitly granted local folder.
/// Callers run each operation on their no-materialization worker.
struct ResidentUploadFolder: Sendable {
    enum Failure: Error { case unavailable, invalidGroup, changed }

    let files: [CloudUploadGroup.File<ResidentLocalFileSource>]
    let subfolders: [ResidentUploadFolder]
    private let url: URL
    private let directory: EntrySnapshot
    private let listedNames: [Data]
    private let maximumEntries: Int
    private let exclusions: [URL]
    private let access: any Sendable

    var name: String { url.lastPathComponent }
    var fileNames: [String] { files.map(\.name) }

    static func observe(_ url: URL, excluding roots: [URL], retaining access: any Sendable,
                        acceptsName: (String) -> Bool, matches: (String, String) -> Bool,
                        allowsEmptyFiles: Bool, maximumFiles: Int = CloudUploadGroupReport.maximumFiles,
                        maximumSubfolders: Int = 0, maximumDepth: Int = 0,
                        matching selection: FileOperationSelection? = nil, matchingLeaf: EntrySnapshot? = nil,
                        checking check: () throws -> Void = { try Task.checkCancellation() }) throws -> Self {
        try check()
        guard acceptsName(url.lastPathComponent), (1...CloudUploadGroupReport.maximumFiles).contains(maximumFiles) else { throw Failure.unavailable }
        let anchor = try residentDirectory(url, excluding: roots)
        if let selection, !selection.matchesSnapshot(anchor.identity, at: anchor.url) { throw Failure.changed }
        if let matchingLeaf, matchingLeaf != anchor.identity { throw Failure.changed }
        var remainingFiles = maximumFiles
        var remainingFolders = maximumSubfolders
        func capture(in folder: DirectoryAnchor, depth: Int) throws -> Self {
            let limit = maximumFiles + (depth < maximumDepth ? remainingFolders : 0)
            let names = try Self.names(in: folder, limit: limit, checking: check)
            guard names.allSatisfy(acceptsName) else { throw Failure.invalidGroup }
            for index in names.indices where names[..<index].contains(where: { matches(names[index], $0) }) {
                throw Failure.invalidGroup
            }
            var files: [CloudUploadGroup.File<ResidentLocalFileSource>] = [], children: [Self] = []
            for name in names {
                try check()
                let item = folder.url.appendingPathComponent(name)
                guard !KnownCloudLocation.contains(item, including: roots) else { throw Failure.unavailable }
                var metadata = stat()
                guard fstatat(folder.fd, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0, metadata.st_dev == folder.device else {
                    throw Failure.changed
                }
                if metadata.st_mode & S_IFMT == S_IFDIR {
                    guard depth < maximumDepth, remainingFolders > 0 else { throw Failure.unavailable }
                    remainingFolders -= 1
                    let child = folder.url.appendingPathComponent(name, isDirectory: true)
                    let entered = try folder.openDescendant(child, requiringResident: true)
                    guard entered.identity == EntrySnapshot(metadata) else { throw Failure.changed }
                    try requireResident(entered, excluding: roots)
                    children.append(try capture(in: entered, depth: depth + 1))
                } else {
                    guard remainingFiles > 0 else { throw Failure.invalidGroup }
                    let observed = try ResidentLocalFileSource.observe(item, maximumBytes: CloudUploadGroupReport.maximumFileBytes,
                        excluding: roots, matchingParent: folder.identity, matchingLeaf: EntrySnapshot(metadata), check: check)
                    try observed.validate(requiresUnquarantinedSource: false, check: check)
                    guard allowsEmptyFiles || observed.byteCount > 0 else { throw Failure.invalidGroup }
                    files.append(.init(name: name, bytes: observed.byteCount, source: observed))
                    remainingFiles -= 1
                }
            }
            let result = Self(files: files, subfolders: children, url: folder.url, directory: folder.identity,
                listedNames: names.map { Data($0.utf8) }, maximumEntries: limit, exclusions: roots, access: access)
            try result.checkNames(in: folder, checking: check)
            return result
        }
        let observed = try capture(in: anchor, depth: 0)
        try observed.validate(in: anchor, excluding: roots, checking: check)
        return observed
    }

    func validate(excluding roots: [URL], checking check: () throws -> Void = { try Task.checkCancellation() }) throws {
        defer { withExtendedLifetime(access) {} }
        try check()
        let anchor = try Self.residentDirectory(url, excluding: exclusions + roots)
        try validate(in: anchor, excluding: exclusions + roots, checking: check)
    }

    private func validate(in anchor: DirectoryAnchor, excluding roots: [URL], checking check: () throws -> Void) throws {
        try checkNames(in: anchor, checking: check)
        for file in files { try file.source.validate(excluding: roots, requiresUnquarantinedSource: false, check: check) }
        for subfolder in subfolders {
            try check()
            guard !KnownCloudLocation.contains(subfolder.url, including: roots) else { throw Failure.unavailable }
            let child = try anchor.openDescendant(subfolder.url, requiringResident: true)
            try Self.requireResident(child, excluding: roots)
            try subfolder.validate(in: child, excluding: roots, checking: check)
        }
        try checkNames(in: anchor, checking: check)
    }

    func read(_ file: ResidentLocalFileSource, excluding roots: [URL]) throws -> Data {
        defer { withExtendedLifetime(access) {} }
        let anchor = try Self.residentDirectory(url, excluding: exclusions + roots)
        try checkNames(in: anchor)
        let body = try file.read(excluding: roots, requiresUnquarantinedSource: false, check: { try Task.checkCancellation() })
        try checkNames(in: anchor)
        return body
    }

    private func checkNames(in anchor: DirectoryAnchor, checking check: () throws -> Void = { try Task.checkCancellation() }) throws {
        try check()
        guard anchor.identity == directory, try Self.names(in: anchor, limit: maximumEntries, checking: check).map({ Data($0.utf8) }) == listedNames,
              try EntrySnapshot(fd: anchor.fd) == directory else { throw Failure.changed }
    }

    private static func names(in directory: DirectoryAnchor, limit: Int, checking check: () throws -> Void) throws -> [String] {
        try checkedDirectoryNames(in: directory, limit: limit, checking: check)
    }

    private static func residentDirectory(_ url: URL, excluding roots: [URL]) throws -> DirectoryAnchor {
        try Task.checkCancellation()
        guard url.isFileURL, url.path != "/", url.query == nil, url.fragment == nil,
              !KnownCloudLocation.contains(url, including: roots) else { throw Failure.unavailable }
        let anchor = try DirectoryAnchor(url, resolve: false)
        try requireResident(anchor, excluding: roots)
        return anchor
    }

    private static func requireResident(_ anchor: DirectoryAnchor, excluding roots: [URL]) throws {
        var native = stat()
        guard !KnownCloudLocation.contains(anchor.url, including: roots), anchor.isOnLocalVolume, fstat(anchor.fd, &native) == 0,
              native.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else { throw Failure.unavailable }
        let values = try anchor.url.resourceValues(forKeys: [.isAliasFileKey, .isUbiquitousItemKey, .isPackageKey])
        guard values.isAliasFile != true, values.isUbiquitousItem != true, values.isPackage != true else { throw Failure.unavailable }
        try anchor.validate()
        guard try EntrySnapshot(fd: anchor.fd) == anchor.identity else { throw Failure.changed }
    }
}
