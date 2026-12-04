import ExplorerCore
import FileOperations
import Foundation
import LocalStorage

extension LocalFileSystem {
    @_spi(ApplicationOwnership)
    public func observeGoogleDriveUpload(_ url: URL, excluding chosenCloudRoots: [URL], retaining lifetime: (any Sendable)?,
                                         allowingLargeFile: Bool = false, matching expected: FileOperationSelection? = nil)
        async throws -> GoogleDriveLocalUpload {
        try await locationRead(retaining: lifetime) { cancellation in
            try DatalessFilePolicy.withoutMaterialization {
                try GoogleDriveLocalUpload.observe(url, excluding: chosenCloudRoots, allowingLargeFile: allowingLargeFile,
                    matching: expected, check: cancellation.check)
            }
        }
    }

    func readGoogleDriveUpload(_ selection: GoogleDriveLocalUpload, retaining lifetime: (any Sendable)?,
                               excluding roots: [URL] = []) async throws -> Data {
        try await locationRead(retaining: lifetime) { cancellation in
            try DatalessFilePolicy.withoutMaterialization { try selection.read(excluding: roots, check: cancellation.check) }
        }
    }

    func captureGoogleDriveUpload(_ selection: GoogleDriveLocalUpload, in spool: ProviderTransferSpool,
                                  retaining lifetime: (any Sendable)?, excluding roots: [URL] = []) async throws -> ProviderStagedTransferBody {
        try await locationRead(retaining: lifetime) { cancellation in
            try DatalessFilePolicy.withoutMaterialization { try selection.capture(in: spool, excluding: roots, check: cancellation.check) }
        }
    }

    func validateGoogleDriveUpload(_ selection: GoogleDriveLocalUpload, retaining lifetime: (any Sendable)?,
                                   excluding roots: [URL] = []) async throws {
        try await locationRead(retaining: lifetime) { cancellation in
            try DatalessFilePolicy.withoutMaterialization { try selection.validate(excluding: roots, check: cancellation.check) }
        }
    }

    @_spi(ApplicationOwnership)
    public func observeGoogleDriveFolderUpload(_ url: URL, excluding cloudRoots: [URL], retaining lifetime: (any Sendable)?,
                                             allowingSubfolders: Bool = false)
        async throws -> GoogleDriveLocalFolderUpload {
        try await locationRead(retaining: lifetime) { cancellation in
            try DatalessFilePolicy.withoutMaterialization {
                try GoogleDriveLocalFolderUpload.observe(url, excluding: cloudRoots, retaining: lifetime,
                    allowingSubfolders: allowingSubfolders, checking: cancellation.check)
            }
        }
    }

    @_spi(ApplicationOwnership)
    public func observeGoogleDriveDrop(_ url: URL, excluding cloudRoots: [URL], retaining lifetime: (any Sendable)?,
                                      allowingLargeFile: Bool, matching expected: FileOperationSelection?,
                                      allowingSubfolders: Bool = false) async throws -> GoogleDriveLocalDrop {
        try await locationRead(retaining: lifetime) { cancellation in
            try DatalessFilePolicy.withoutMaterialization {
                try GoogleDriveLocalDrop.observe(url, excluding: cloudRoots, allowingLargeFile: allowingLargeFile,
                    matching: expected, retaining: lifetime, allowingSubfolders: allowingSubfolders, checking: cancellation.check)
            }
        }
    }

    func validateGoogleDriveFolderUpload(_ selection: GoogleDriveLocalFolderUpload, retaining lifetime: (any Sendable)?,
                                       excluding extraRoots: [URL] = []) async throws {
        try await locationRead(retaining: lifetime) { cancellation in
            try DatalessFilePolicy.withoutMaterialization { try selection.validate(excluding: extraRoots, checking: cancellation.check) }
        }
    }

}
