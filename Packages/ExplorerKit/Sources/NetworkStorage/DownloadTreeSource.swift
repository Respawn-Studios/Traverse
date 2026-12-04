import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage

extension DownloadTreeManifest {
    init(_ value: SFTPFolderManifest) throws {
        try self.init(nodes: value.nodes.map { .init(components: $0.components, size: $0.directory ? nil : $0.size) })
        guard files == value.files, folders == value.folders, logicalBytes == value.logicalBytes,
              longestPathBytes == value.longestPathBytes else { throw RemoteDownloadStorageFailure.changed }
    }
}

/// Closed source association; no provider abstraction or caller path authority.
enum DownloadTreeSource: Sendable {
    case sftp(SFTPPreparedFolderDownload)
    case smb(SMBPreparedFolderDownload)
    var request: UUID { switch self { case .sftp(let p): p.selection.request; case .smb(let p): p.selection.request } }
    func matches(_ value: SFTPPreparedFolderDownload) -> Bool {
        guard case .sftp(let original) = self else { return false }
        return value.selection == original.selection && value.manifest == original.manifest
    }
    func matches(_ value: SMBPreparedFolderDownload) -> Bool {
        guard case .smb(let original) = self else { return false }
        return value.selection == original.selection && value.manifest == original.manifest
    }
    func localManifest() throws -> DownloadTreeManifest {
        switch self { case .sftp(let p): try .init(p.manifest); case .smb(let p): p.manifest.local }
    }
}
