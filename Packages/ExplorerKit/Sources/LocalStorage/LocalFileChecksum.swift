import CryptoKit
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
import Darwin
import ExplorerCore
import FileOperations
import Foundation

/// A metadata-only selection for hashing one regular file on explicit request.
public struct LocalFileChecksumSelection: Sendable {
    private let url: URL
    private let directory: EntrySnapshot
    private let file: EntrySnapshot

    public init?(matching url: URL, observed: stat) {
        guard url.isFileURL, url.query == nil, url.fragment == nil,
              !AutomaticMetadataPolicy.excludes(url), observed.st_mode & S_IFMT == S_IFREG,
              observed.st_size >= 0, observed.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else { return nil }
        let file = EntrySnapshot(observed)
        guard let directory = try? withoutMaterialization({ () throws -> EntrySnapshot in
            let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
            var current = stat()
            guard parent.isOnLocalVolume,
                  fstatat(parent.fd, url.lastPathComponent, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  current.st_dev == parent.device, EntrySnapshot(current) == file,
                  current.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else { throw LocalStorageError.unavailable }
            try parent.validate()
            return parent.identity
        }) else { return nil }
        self.url = url; self.directory = directory; self.file = file
    }

    func compute(check: () throws -> Void) throws -> String {
        let report = try computeAll(algorithms: [.sha256], check: check)
        guard let digest = report.digests[.sha256] else { throw LocalStorageError.unavailable }
        return digest
    }

    func computeAll(algorithms: Set<FileChecksumAlgorithm> = Set(FileChecksumAlgorithm.allCases),
                    check: () throws -> Void) throws -> FileChecksumReport {
        try withoutMaterialization {
            try check()
            let started = CFAbsoluteTimeGetCurrent()
            let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
            guard parent.isOnLocalVolume, directory.sameObject(as: parent.identity) else { throw LocalStorageError.unavailable }
            let source = try PinnedLocalFileSource(pinnedAt: url, in: parent, expecting: file)
            guard source.observed.flags & UInt32(SF_FIRMLINK) == 0 else { throw LocalStorageError.unavailable }
            let size = UInt64(source.observed.size)
            let chunkBytes = size >= 1_048_576 ? 1_048_576 : (256 << 10)
            if size >= 1_048_576 { _ = fcntl(source.descriptor, F_RDAHEAD, 1) }
            var offset: UInt64 = 0
            var accumulator = StreamingFileChecksum.Accumulator(algorithms: algorithms)
            while offset < size {
                let count = Int(min(UInt64(chunkBytes), size - offset))
                accumulator.update(try source.read(offset, count, maximum: chunkBytes, check: check))
                offset += UInt64(count)
            }
            try source.validate()
            try parent.validate()
            try check()
            return accumulator.finalize(byteCount: source.observed.size, elapsedSeconds: max(0, CFAbsoluteTimeGetCurrent() - started))
        }
    }
}

package enum ResidentChecksumRead {
    package static func run<Value: Sendable, Failure: Error & Sendable>(
        changed: Failure, unavailable: Failure, _ read: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        let worker = Task.detached(priority: .userInitiated) {
            do { return try DatalessFilePolicy.withoutMaterialization(read) }
            catch is CancellationError { throw CancellationError() }
            catch ResidentLocalFileSource.Failure.changed { throw changed }
            catch TextComparisonReadFailure.changed { throw changed }
            catch FileOperationFailure.sourceChanged { throw changed }
            catch { throw unavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
