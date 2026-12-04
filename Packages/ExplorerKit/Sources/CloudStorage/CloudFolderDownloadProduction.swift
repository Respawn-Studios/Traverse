import Darwin
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import Foundation
@_spi(ArchiveProduction) import FileOperations

/// Checked folder members share the normal buffered or privately staged file
/// bodies. The v16 receiver owns local publication, recovery and cold Undo.
struct CloudFolderDownloadProducer: PublicQuarantineTreeProducerV16 {
    static let maximumFiles = 16
    static let maximumFolders = 8
    static let maximumDepth = 4
    static let maximumStagedBytes = 64 << 20
    let manifest: DownloadTreeManifest
    let contents: [CloudDownloadProducer]
    let access: any Sendable

    var publicProducedTreeV16: PublicProducedTreePurposeV16? { .receivedFolder }
    var preview: ArchiveProductionPreview {
        .init(files: manifest.files, folders: manifest.folders, logicalBytes: manifest.logicalBytes, longestPathBytes: manifest.longestPathBytes)
    }

    func validate(check: @Sendable () throws -> Void) throws {
        try check()
        guard manifest.folders <= Self.maximumFolders, manifest.files == contents.count, manifest.files <= Self.maximumFiles,
              manifest.logicalBytes <= Self.maximumStagedBytes,
              manifest.nodes.allSatisfy({ $0.components.count <= Self.maximumDepth }),
              zip(manifest.nodes.filter({ !$0.directory }), contents).allSatisfy({ $0.size == $1.preview.logicalBytes })
        else { throw FileOperationFailure.sourceChanged }
        for member in contents { try member.validate(check: check) }
    }

    func finished() {
        for member in contents { member.finished() }
    }

    func closeAndDrain() async {
        for member in contents { await member.closeAndDrain() }
    }

    func produce(in directory: Int32, check: @Sendable () throws -> Void,
                 progress: @Sendable (UInt64, Int) -> Void) throws -> [ArchiveProducedNode] {
        throw FileOperationFailure.unsupported
    }

    func produce(in directory: Int32, at stage: URL, check: @Sendable () throws -> Void,
                 progress: @Sendable (UInt64, Int) -> Void) throws -> [ArchiveProducedNode] {
        defer { withExtendedLifetime(access) {} }
        try validate(check: check)
        let rootMark = try OSManagedQuarantineCandidate.prepareReceivedTreeNode(directory, at: stage)
        guard fchmod(directory, 0o755) == 0 else { throw DownloadDisk.treeProductionFailure(errno) }
        var identities: [Data: DownloadDisk.Identity] = [Data(): try DownloadDisk.identity(directory)]
        var data = contents.makeIterator()
        var receipts = [ArchiveProducedNode]()
        receipts.reserveCapacity(manifest.nodes.count)
        for node in manifest.nodes.dropFirst() {
            try check()
            let parts = node.components
            guard let leaf = parts.last else { throw FileOperationFailure.sourceChanged }
            let name = String(decoding: leaf, as: UTF8.self), url = nodeURL(node, under: stage)
            let created = try DownloadDisk.withVerifiedTreeNode(directory, parts: Array(parts.dropLast()),
                identities: identities, directory: true, check: check) { parent -> DownloadDisk.Identity? in
                if node.directory {
                    let identity = try createFolder(name, in: parent, at: url)
                    progress(0, 1)
                    return identity
                }
                guard let producer = data.next() else { throw FileOperationFailure.sourceChanged }
                let fd = openat(parent, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw DownloadDisk.treeProductionFailure(errno) }
                defer { close(fd) }
                receipts.append(try producer.produceMarkedFile(into: fd, at: url, treeMember: node.relative, check: check,
                    progress: progress))
                return nil
            }
            if let created { identities[DownloadTreeManifest.pathKey(parts)] = created }
        }
        try rootMark.require(directory, at: stage)
        for node in manifest.nodes where node.directory {
            let receipt = try DownloadDisk.withVerifiedTreeNode(directory, parts: node.components,
                identities: identities, directory: true, check: check) { parent -> ArchiveProducedNode in
                _ = try OSManagedQuarantineCandidate.observeMarkedSource(parent, at: nodeURL(node, under: stage))
                var info = stat()
                guard fstat(parent, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw FileOperationFailure.destinationChanged }
                return .init(relative: node.relative, device: info.st_dev, inode: info.st_ino, kind: S_IFDIR,
                    birthSeconds: info.st_birthtimespec.tv_sec, birthNanoseconds: info.st_birthtimespec.tv_nsec,
                    changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec,
                    size: info.st_size, contentSHA256: nil)
            }
            receipts.append(receipt)
        }
        return receipts
    }

    private func nodeURL(_ node: DownloadTreeManifest.Node, under root: URL) -> URL {
        guard !node.components.isEmpty else { return root }
        var url = root
        for (index, part) in node.components.enumerated() {
            url = url.appendingPathComponent(String(decoding: part, as: UTF8.self),
                isDirectory: node.directory || index + 1 < node.components.count)
        }
        return url
    }

    private func createFolder(_ name: String, in directory: Int32, at url: URL) throws -> DownloadDisk.Identity {
        guard mkdirat(directory, name, 0o700) == 0 else { throw DownloadDisk.treeProductionFailure(errno) }
        let fd = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DownloadDisk.treeProductionFailure(errno) }
        defer { close(fd) }
        let mark = try OSManagedQuarantineCandidate.prepareReceivedTreeNode(fd, at: url)
        guard fchmod(fd, 0o755) == 0 else { throw DownloadDisk.treeProductionFailure(errno) }
        try mark.require(fd, at: url)
        return try DownloadDisk.identity(fd)
    }
}
