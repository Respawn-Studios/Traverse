import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import Darwin
import ExplorerCore
import FileOperations
import Foundation
import os

/// Checks streamed bytes without creating or retaining a second copy.
actor ProviderStreamDigest {
    private var sha256 = SHA256()
    private var md5: Insecure.MD5?
    private var received = 0
    private let length: Int
    private let changed: any Error
    private let expectedMD5: String?

    init(length: Int, changed: any Error, expectedMD5: String? = nil) {
        self.length = length
        self.changed = changed
        self.expectedMD5 = expectedMD5
        md5 = expectedMD5.map { _ in Insecure.MD5() }
    }

    func append(_ bytes: Data, at offset: Int) throws {
        guard !bytes.isEmpty, offset == received, bytes.count <= length - received else { throw changed }
        sha256.update(data: bytes)
        md5?.update(data: bytes)
        received += bytes.count
    }

    func digest() throws -> Data {
        guard received == length else { throw changed }
        if let expectedMD5 {
            guard let md5, md5.finalize().map({ String(format: "%02x", Int($0)) }).joined() == expectedMD5 else { throw changed }
        }
        return Data(sha256.finalize())
    }
}

/// Holds exact transfer bytes until their next worker takes ownership. The
/// empty backing file loses its name before any file data enters it.
final class ProviderTransferSpool: @unchecked Sendable {
    enum GoogleDrivePurpose: Sendable { case download, retainedRevision(md5: String), upload }
    static let chunkBytes = 64 << 10
    private let descriptorLock = NSLock()
    private var descriptor: Int32?
    private let identity: EntrySnapshot
    private let expectedBytes: Int
    private let expectedProviderMD5: String?
    private let expectedProviderSHA1: String?
    private let changed: any Error
    private let executor = DownloadExecutor()
    // All descriptor access and preparation state is protected by the same
    // lock. Network reads/writes run on the serial worker. A local capture
    // runs on the existing filesystem worker with the source held open.
    private var received = 0
    private var hash = SHA256()
    private var providerMD5: Insecure.MD5?
    private var providerSHA1: Insecure.SHA1?
    private var sealed = false

    private init(descriptor: Int32, identity: EntrySnapshot, expectedBytes: Int, changed: any Error,
                 expectedProviderMD5: String?, expectedProviderSHA1: String?) {
        self.descriptor = descriptor
        self.identity = identity
        self.expectedBytes = expectedBytes
        self.changed = changed
        self.expectedProviderMD5 = expectedProviderMD5
        self.expectedProviderSHA1 = expectedProviderSHA1
        providerMD5 = expectedProviderMD5.map { _ in Insecure.MD5() }
        providerSHA1 = expectedProviderSHA1.map { _ in Insecure.SHA1() }
    }

    static func openGoogleDrive(in stateDirectory: URL, expectedBytes: Int,
                                for purpose: GoogleDrivePurpose = .download) async throws -> ProviderTransferSpool {
        let downloadBounds = (GoogleDriveSession.maximumBufferedDownloadBytes + 1)...GoogleDriveSession.maximumDownloadBytes
        let limits: (ClosedRange<Int>, GoogleDriveFailure, String?) = switch purpose {
        case .download: (downloadBounds, .downloadStorageUnavailable, nil)
        case .retainedRevision(let md5): (downloadBounds, .downloadStorageUnavailable, md5)
        case .upload: ((GoogleDriveLocalUpload.maximumBytes + 1)...GoogleDriveLocalUpload.maximumSingleFileBytes,
                       .uploadStorageUnavailable, nil)
        }
        let (bounds, unavailable, checksum) = limits
        guard bounds.contains(expectedBytes) else { throw GoogleDriveFailure.responseLimit }
        let namespace = GoogleDriveRecordStorage.Namespace.downloadSpools
        return try await open(in: .init(stateDirectory: stateDirectory,
            namespace: .init(leaf: namespace.leaf, marker: namespace.marker, markerBytes: namespace.markerBytes)),
            expectedBytes: expectedBytes, unavailable: unavailable, changed: GoogleDriveFailure.changed,
            expectedProviderMD5: checksum)
    }

    static func openWebDAVDownload(in stateDirectory: URL, expectedBytes: Int, provider: WebDAVProvider,
                                  kind: WebDAVStagedDownloadKind) async throws -> ProviderTransferSpool {
        guard kind.bytes.contains(expectedBytes)
        else { throw WebDAVFailure.responseLimit }
        let namespace: PrivateProviderRecords.Namespace = switch provider {
        case .nextcloud:
            .init(leaf: "nextcloud-download-staging", marker: ".traverse-nextcloud-download-v1",
                  markerBytes: Data("Traverse Nextcloud download staging v1\n".utf8))
        case .ownCloudServer, .openCloud, .ownCloudInfiniteScale, .standard, .pydioCells, .koofr, .hetznerStorageBox, .pCloud, .kDrive, .synology, .fastmail:
            .init(leaf: "webdav-download-staging", marker: ".traverse-webdav-download-v1",
                  markerBytes: Data("Traverse WebDAV download staging v1\n".utf8))
        }
        return try await open(in: .init(stateDirectory: stateDirectory, namespace: namespace), expectedBytes: expectedBytes,
                              unavailable: WebDAVFailure.downloadStagingUnavailable, changed: WebDAVFailure.changed)
    }

    static func openWebDAVUpload(in stateDirectory: URL, expectedBytes: Int, route: WebDAVChunkedUpload) async throws -> ProviderTransferSpool {
        guard route.stagedByteRange.contains(expectedBytes) else { throw WebDAVFailure.responseLimit }
        let namespace: PrivateProviderRecords.Namespace = switch route {
        case .nextcloud:
            .init(leaf: "nextcloud-upload-staging", marker: ".traverse-nextcloud-upload-v1",
                markerBytes: Data("Traverse Nextcloud upload staging v1\n".utf8))
        case .ownCloudServer:
            .init(leaf: "owncloud-upload-staging", marker: ".traverse-owncloud-upload-v1",
                markerBytes: Data("Traverse ownCloud upload staging v1\n".utf8))
        }
        return try await open(in: .init(stateDirectory: stateDirectory, namespace: namespace), expectedBytes: expectedBytes,
                             unavailable: WebDAVFailure.uploadStagingUnavailable, changed: WebDAVFailure.changed)
    }

    static func openS3Download(in stateDirectory: URL, expectedBytes: Int) async throws -> ProviderTransferSpool {
        guard (CloudDownloadProducer.maximumBufferedBytes + 1...S3BucketSession.maximumAmazonDownloadBytes).contains(expectedBytes)
        else { throw S3Failure.responseLimit }
        let namespace = PrivateProviderRecords.Namespace(leaf: "s3-download-staging",
            marker: ".traverse-s3-download-v1", markerBytes: Data("Traverse S3 download staging v1\n".utf8))
        return try await open(in: .init(stateDirectory: stateDirectory, namespace: namespace), expectedBytes: expectedBytes,
                              unavailable: S3Failure.downloadStagingUnavailable, changed: S3Failure.changed)
    }

    static func openS3Upload(in stateDirectory: URL, expectedBytes: Int) async throws -> ProviderTransferSpool {
        guard S3UploadSource.stagedSizes.contains(expectedBytes) else { throw S3Failure.responseLimit }
        let namespace = PrivateProviderRecords.Namespace(leaf: "s3-staged-uploads",
            marker: ".traverse-s3-staged-upload-v1", markerBytes: Data("Traverse S3 staged upload v1\n".utf8))
        return try await open(in: .init(stateDirectory: stateDirectory, namespace: namespace), expectedBytes: expectedBytes,
                              unavailable: S3Failure.uploadStagingUnavailable, changed: S3Failure.changed)
    }

    static func openSeafileDownload(in stateDirectory: URL, expectedBytes: Int) async throws -> ProviderTransferSpool {
        guard SeafileSession.stagedDownloadSizes.contains(expectedBytes) else { throw SeafileFailure.responseLimit }
        let namespace = PrivateProviderRecords.Namespace(leaf: "seafile-download-staging",
            marker: ".traverse-seafile-download-v1", markerBytes: Data("Traverse Seafile download staging v1\n".utf8))
        return try await open(in: .init(stateDirectory: stateDirectory, namespace: namespace), expectedBytes: expectedBytes,
                              unavailable: SeafileFailure.downloadStagingUnavailable, changed: SeafileFailure.changed)
    }

    static func openDropboxDownload(in stateDirectory: URL, expectedBytes: Int) async throws -> ProviderTransferSpool {
        guard DropboxSession.stagedDownloadSizes.contains(expectedBytes) else { throw DropboxFailure.responseLimit }
        let namespace = PrivateProviderRecords.Namespace(leaf: "dropbox-download-staging",
            marker: ".traverse-dropbox-download-v1", markerBytes: Data("Traverse Dropbox download staging v1\n".utf8))
        return try await open(in: .init(stateDirectory: stateDirectory, namespace: namespace), expectedBytes: expectedBytes,
                              unavailable: DropboxFailure.downloadStagingUnavailable, changed: DropboxFailure.changed)
    }

    static func openDropboxUpload(in stateDirectory: URL, expectedBytes: Int) async throws -> ProviderTransferSpool {
        guard DropboxUploadSelection.stagedSizes.contains(expectedBytes) else { throw DropboxFailure.responseLimit }
        let namespace = PrivateProviderRecords.Namespace(leaf: "dropbox-upload-staging",
            marker: ".traverse-dropbox-upload-v1", markerBytes: Data("Traverse Dropbox upload staging v1\n".utf8))
        return try await open(in: .init(stateDirectory: stateDirectory, namespace: namespace), expectedBytes: expectedBytes,
                              unavailable: DropboxFailure.uploadStagingUnavailable, changed: DropboxFailure.localUploadChanged)
    }

    static func openPCloudDownload(in stateDirectory: URL, expectedBytes: Int, sha1: String) async throws -> ProviderTransferSpool {
        guard PCloudRESTSession.stagedDownloadSizes.contains(expectedBytes) else { throw PCloudRESTFailure.responseLimit }
        let namespace = PrivateProviderRecords.Namespace(leaf: "pcloud-download-staging",
            marker: ".traverse-pcloud-download-v1", markerBytes: Data("Traverse pCloud download staging v1\n".utf8))
        return try await open(in: .init(stateDirectory: stateDirectory, namespace: namespace), expectedBytes: expectedBytes,
            unavailable: PCloudRESTFailure.downloadStagingUnavailable, changed: PCloudRESTFailure.unexpectedReply,
            expectedProviderSHA1: sha1)
    }

    static func openKDriveDownload(in stateDirectory: URL, expectedBytes: Int) async throws -> ProviderTransferSpool {
        guard KDriveRESTSession.stagedDownloadSizes.contains(expectedBytes) else { throw KDriveRESTFailure.responseLimit }
        let namespace = PrivateProviderRecords.Namespace(leaf: "kdrive-download-staging",
            marker: ".traverse-kdrive-download-v1", markerBytes: Data("Traverse kDrive download staging v1\n".utf8))
        return try await open(in: .init(stateDirectory: stateDirectory, namespace: namespace), expectedBytes: expectedBytes,
            unavailable: KDriveRESTFailure.downloadStagingUnavailable, changed: KDriveRESTFailure.unexpectedReply)
    }

    static func openKoofrDownload(in stateDirectory: URL, expectedBytes: Int, md5: String) async throws -> ProviderTransferSpool {
        guard KoofrRESTSession.stagedDownloadSizes.contains(expectedBytes) else { throw KoofrRESTFailure.responseLimit }
        let namespace = PrivateProviderRecords.Namespace(leaf: "koofr-download-staging",
            marker: ".traverse-koofr-download-v1", markerBytes: Data("Traverse Koofr download staging v1\n".utf8))
        return try await open(in: .init(stateDirectory: stateDirectory, namespace: namespace), expectedBytes: expectedBytes,
            unavailable: KoofrRESTFailure.downloadStagingUnavailable, changed: KoofrRESTFailure.unexpectedReply,
            expectedProviderMD5: md5)
    }

    static func openOneDriveDownload(in stateDirectory: URL, expectedBytes: Int) async throws -> ProviderTransferSpool {
        guard OneDriveSession.stagedDownloadSizes.contains(expectedBytes) else { throw OneDriveFailure.responseLimit }
        let namespace = PrivateProviderRecords.Namespace(leaf: "onedrive-download-staging",
            marker: ".traverse-onedrive-download-v1", markerBytes: Data("Traverse OneDrive download staging v1\n".utf8))
        return try await open(in: .init(stateDirectory: stateDirectory, namespace: namespace), expectedBytes: expectedBytes,
                              unavailable: OneDriveFailure.downloadStagingUnavailable, changed: OneDriveFailure.changed)
    }

    static func openOneDriveUpload(in stateDirectory: URL, expectedBytes: Int) async throws -> ProviderTransferSpool {
        guard OneDriveUploadSelection.stagedSizes.contains(expectedBytes) else { throw OneDriveFailure.responseLimit }
        let namespace = PrivateProviderRecords.Namespace(leaf: "onedrive-upload-staging",
            marker: ".traverse-onedrive-upload-v1", markerBytes: Data("Traverse OneDrive upload staging v1\n".utf8))
        return try await open(in: .init(stateDirectory: stateDirectory, namespace: namespace), expectedBytes: expectedBytes,
                              unavailable: OneDriveFailure.uploadStagingUnavailable, changed: OneDriveFailure.localUploadChanged)
    }

    private static func open(in storage: PrivateProviderRecords, expectedBytes: Int, unavailable: any Error,
                             changed: any Error, expectedProviderMD5: String? = nil,
                             expectedProviderSHA1: String? = nil) async throws -> ProviderTransferSpool {
        do {
            return try await storage.locked(create: true) { directory in
                guard let directory else { throw unavailable }
                let names = try OperationJournal.privateDirectoryEntries(in: directory, limit: 8)
                guard names.allSatisfy(storage.namespace.isInfrastructure) else { throw unavailable }
                let leaf = ".receiving"
                let fd = openat(directory.fd, leaf, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw unavailable }
                var adopted = false
                defer { if !adopted { close(fd) } }
                let first = try EntrySnapshot(fd: fd)
                try directory.validate()
                guard isOwnedFile(fd, links: 1, size: 0), try EntrySnapshot(parent: directory.fd, name: leaf) == first,
                      unlinkat(directory.fd, leaf, 0) == 0, fsync(directory.fd) == 0,
                      isOwnedFile(fd, links: 0, size: 0), try EntrySnapshot(fd: fd).sameObject(as: first) else {
                    throw unavailable
                }
                try directory.validate()
                adopted = true
                return .init(descriptor: fd, identity: first, expectedBytes: expectedBytes, changed: changed,
                             expectedProviderMD5: expectedProviderMD5, expectedProviderSHA1: expectedProviderSHA1)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw unavailable }
    }

    deinit {
        if let fd = descriptor { DispatchQueue.global(qos: .utility).async { close(fd) } }
    }

    func append(_ chunk: Data, offset: Int) async throws {
        try await executor.perform { [self] in
            try withDescriptor { try append(chunk, offset: offset, to: $0, check: {}) }
        }
    }

    func seal(expectedSHA256: String?) async throws -> ProviderStagedTransferBody {
        try await executor.perform { [self] in
            try withDescriptor { try seal($0, expectedSHA256: expectedSHA256) }
        }
    }

    func capture(_ source: Int32, check: () throws -> Void) throws -> ProviderStagedTransferBody {
        try withDescriptor { fd in
            guard !sealed, received == 0 else { throw changed }
            for offset in stride(from: 0, to: expectedBytes, by: Self.chunkBytes) {
                try check()
                let chunk = try Self.read(source, count: min(Self.chunkBytes, expectedBytes - offset), at: offset, check: check)
                try append(chunk, offset: offset, to: fd, check: check)
            }
            try check()
            return try seal(fd, expectedSHA256: nil)
        }
    }

    private func append(_ chunk: Data, offset: Int, to fd: Int32, check: () throws -> Void) throws {
        guard !sealed, offset == received, !chunk.isEmpty, chunk.count <= Self.chunkBytes,
              chunk.count <= expectedBytes - received, Self.isOwnedFile(fd, links: 0, size: received) else {
            throw changed
        }
        try Self.write(chunk, to: fd, offset: received, check: check)
        hash.update(data: chunk)
        providerMD5?.update(data: chunk)
        providerSHA1?.update(data: chunk)
        received += chunk.count
    }

    private func seal(_ fd: Int32, expectedSHA256: String?) throws -> ProviderStagedTransferBody {
        guard !sealed else { throw changed }
        sealed = true
        let digest = Data(hash.finalize())
        guard received == expectedBytes, Self.isOwnedFile(fd, links: 0, size: expectedBytes),
              expectedSHA256.map({ expected in digest.map { String(format: "%02x", $0) }.joined() == expected }) != false else {
            throw changed
        }
        if let expectedProviderMD5 {
            guard providerMD5?.finalize().map({ String(format: "%02x", $0) }).joined() == expectedProviderMD5 else { throw changed }
        }
        if let expectedProviderSHA1 {
            guard providerSHA1?.finalize().map({ String(format: "%02x", $0) }).joined() == expectedProviderSHA1 else { throw changed }
        }
        let stamp = try EntrySnapshot(fd: fd)
        guard stamp.sameObject(as: identity) else { throw changed }
        return .init(spool: self, stamp: stamp, digest: digest, length: received)
    }

    fileprivate func validate(_ stamp: EntrySnapshot) throws {
        try withDescriptor { try require(stamp, on: $0) }
    }

    fileprivate func duplicateForUpload(_ stamp: EntrySnapshot) throws -> Int32 {
        try withDescriptor { descriptor in
            try require(stamp, on: descriptor)
            let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
            guard duplicate >= 0 else { throw FileOperationFailure.ioFailure }
            return duplicate
        }
    }

    private func require(_ stamp: EntrySnapshot, on fd: Int32) throws {
        guard try EntrySnapshot(fd: fd) == stamp, Self.isOwnedFile(fd, links: 0, size: expectedBytes) else {
            throw FileOperationFailure.sourceChanged
        }
    }

    fileprivate func readChunks(_ stamp: EntrySnapshot, check: () throws -> Void, consume: (Data, Int) throws -> Void) throws {
        try withDescriptor { fd in
            try require(stamp, on: fd)
            var offset = 0
            while offset < expectedBytes {
                try check()
                let count = min(Self.chunkBytes, expectedBytes - offset)
                let chunk = try Self.read(fd, count: count, at: offset, check: check)
                try consume(chunk, offset)
                offset += count
            }
            try require(stamp, on: fd)
        }
    }

    fileprivate func readUploadPart(_ range: Range<Int>, stamp: EntrySnapshot, maximumBytes: Int) async throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= expectedBytes,
              (1...maximumBytes).contains(range.count) else {
            throw FileOperationFailure.invalidRequest
        }
        try Task.checkCancellation()
        let result = try await executor.perform { [self] in
            try withDescriptor { fd in
                try require(stamp, on: fd)
                let part = try Self.read(fd, count: range.count, at: range.lowerBound)
                try require(stamp, on: fd)
                return part
            }
        }
        try Task.checkCancellation()
        return result
    }

    private func withDescriptor<Value>(_ read: (Int32) throws -> Value) throws -> Value {
        try descriptorLock.withLock {
            guard let descriptor else { throw FileOperationFailure.sourceChanged }
            return try read(descriptor)
        }
    }

    fileprivate func closeOnWorker() {
        descriptorLock.withLock {
            if let descriptor {
                close(descriptor)
                self.descriptor = nil
            }
        }
    }

    func closeAndDrain() async {
        await executor.drain { [self] in closeOnWorker() }
    }

    static func write(_ bytes: Data, to fd: Int32, offset: Int, check: () throws -> Void = {},
                      progress: (Int) -> Void = { _ in }) throws {
        try bytes.withUnsafeBytes { buffer in
            var written = 0
            while written < buffer.count {
                try check()
                let amount = pwrite(fd, buffer.baseAddress!.advanced(by: written), min(chunkBytes, buffer.count - written),
                    off_t(offset + written))
                if amount < 0, errno == EINTR { continue }
                guard amount > 0 else {
                    switch errno {
                    case ENOSPC: throw FileOperationFailure.outOfSpace
                    case EDQUOT: throw FileOperationFailure.quotaExceeded
                    default: throw FileOperationFailure.ioFailure
                    }
                }
                written += amount
                progress(amount)
            }
        }
    }

    private static func read(_ fd: Int32, count: Int, at offset: Int, check: () throws -> Void = {}) throws -> Data {
        var chunk = Data(count: count)
        try chunk.withUnsafeMutableBytes { buffer in
            var filled = 0
            while filled < count {
                try check()
                let n = pread(fd, buffer.baseAddress!.advanced(by: filled), count - filled, off_t(offset + filled))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw FileOperationFailure.sourceChanged }
                filled += n
            }
        }
        return chunk
    }

    private static func isOwnedFile(_ fd: Int32, links: UInt16, size: Int) -> Bool {
        var value = stat()
        return fstat(fd, &value) == 0 && value.st_nlink == links && value.st_size == Int64(size)
            && value.st_mode & S_IFMT == S_IFREG && value.st_mode & 0o7777 == 0o600 && value.st_uid == geteuid()
            && value.st_flags & UInt32(SF_DATALESS) == 0
    }
}

struct ProviderStagedTransferBody: Sendable {
    fileprivate let spool: ProviderTransferSpool
    fileprivate let stamp: EntrySnapshot
    let digest: Data
    let length: Int

    func validate() throws { try spool.validate(stamp) }

    func duplicateForUpload() throws -> Int32 { try spool.duplicateForUpload(stamp) }

    func readChunks(check: () throws -> Void, consume: (Data, Int) throws -> Void) throws {
        try spool.readChunks(stamp, check: check, consume: consume)
    }

    func readUploadPart(_ range: Range<Int>, maximumBytes: Int = GoogleDriveResumableUpload.maximumChunkBytes) async throws -> Data {
        try await spool.readUploadPart(range, stamp: stamp, maximumBytes: maximumBytes)
    }

    func closeOnWorker() { spool.closeOnWorker() }
    func closeAndDrain() async { await spool.closeAndDrain() }
}

/// The streaming request owns a separate descriptor until URLSession releases
/// its task delegate. Connection retries cannot request a replacement stream.
final class ProviderStagedUploadInput: NSObject, URLSessionTaskDelegate {
    typealias Progress = @MainActor @Sendable (Int, Int) -> Void
    private let descriptor: Int32
    let length: Int
    private let unavailable: any Error
    private let progress: Progress?
    private let lastReport = OSAllocatedUnfairLock(initialState: 0)

    init(_ body: ProviderStagedTransferBody, unavailable: any Error, progress: Progress?) throws {
        do { descriptor = try body.duplicateForUpload() }
        catch let failure as FileOperationFailure where failure == .ioFailure { throw unavailable }
        self.unavailable = unavailable
        length = body.length
        self.progress = progress
    }

    deinit { close(descriptor) }

    func stream() throws -> InputStream {
        guard let stream = InputStream(fileAtPath: "/dev/fd/\(descriptor)") else { throw unavailable }
        return stream
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, needNewBodyStream completionHandler: @escaping @Sendable (InputStream?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard let progress, (0...Int64(length)).contains(totalBytesSent) else { return }
        let sent = Int(totalBytesSent)
        let update = lastReport.withLock { last in
            guard sent > last, sent == length || sent - last >= 1 << 20 else { return false }
            last = sent
            return true
        }
        if update { Task { @MainActor [length] in progress(sent, length) } }
    }
}
