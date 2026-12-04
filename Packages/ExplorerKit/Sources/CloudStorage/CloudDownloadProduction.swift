import CryptoKit
import Darwin
import Foundation
@_spi(ArchiveProduction) import FileOperations

/// Receives provider bytes checked against the selected version. The shared received
/// file worker owns publication, recovery and Undo. The fetched bytes never
/// become a named file before its private stage has a verified public mark.
struct CloudDownloadProducer: PublicQuarantineReceivedFileProducer {
    static let maximumBufferedBytes = 16 << 20
    private enum Body: Sendable { case memory(Data), staged(ProviderStagedTransferBody) }
    private let body: Body
    private let access: any Sendable

    init(body: Data, access: any Sendable) {
        self.body = .memory(body)
        self.access = access
    }

    init(staged body: ProviderStagedTransferBody, access: any Sendable) {
        self.body = .staged(body)
        self.access = access
    }

    static func readEarlierVersion(to destination: URL, using operations: RecoverableFileOperations,
        chosenCloudRoots: [URL], confirming current: @MainActor @Sendable () -> Bool,
        validating versionIsCurrent: () async throws -> Void, reading read: () async throws -> Data)
        async throws -> (LocalFilePublicationDirectory, Data) {
        let target = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
            chosenCloudRoots: chosenCloudRoots)
        try await operations.checkLocalDownloadDestinations(target, names: [destination.lastPathComponent])
        guard await current() else { throw FileOperationFailure.sourceChanged }
        try await versionIsCurrent()
        guard await current() else { throw FileOperationFailure.sourceChanged }
        let bytes = try await read()
        try await versionIsCurrent()
        return (target, bytes)
    }

    private var bodySize: Int {
        switch body { case .memory(let data): data.count; case .staged(let staged): staged.length }
    }

    var preview: ArchiveProductionPreview {
        .init(files: 1, folders: 0, logicalBytes: UInt64(bodySize), longestPathBytes: 0)
    }

    func validate(check: @Sendable () throws -> Void) throws {
        try check()
        switch body {
        case .memory(let data):
            guard data.count <= Self.maximumBufferedBytes else { throw FileOperationFailure.invalidRequest }
        case .staged(let staged):
            try staged.validate()
        }
    }

    func produce(into descriptor: Int32, check: @Sendable () throws -> Void,
                 progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode {
        throw FileOperationFailure.unsupported
    }

    func finished() {
        if case .staged(let staged) = body { staged.closeOnWorker() }
    }

    func closeAndDrain() async {
        if case .staged(let staged) = body { await staged.closeAndDrain() }
    }

    func producePublicQuarantined(into descriptor: Int32, at stageURL: URL, check: @Sendable () throws -> Void,
        progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode {
        try produceMarkedFile(into: descriptor, at: stageURL, treeMember: nil, check: check, progress: progress)
    }

    func produceMarkedFile(into descriptor: Int32, at stageURL: URL, treeMember: String?,
        check: @Sendable () throws -> Void, progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode {
        defer { withExtendedLifetime(access) {} }
        try validate(check: check)
        let mark: OSManagedQuarantineCandidate.Witness
        do {
            mark = if treeMember != nil { try OSManagedQuarantineCandidate.prepareReceivedTreeNode(descriptor, at: stageURL) }
            else { try OSManagedQuarantineCandidate.prepareReceivedEmptyStage(descriptor, at: stageURL) }
        }
        catch { throw FileOperationFailure.copyMetadataMismatch }
        let digest = try copyBody(to: descriptor, check: check, progress: progress)
        guard fchmod(descriptor, 0o644) == 0 else { throw FileOperationFailure.ioFailure }
        do { try mark.require(descriptor, at: stageURL) }
        catch { throw FileOperationFailure.copyMetadataMismatch }
        var after = stat()
        guard fstat(descriptor, &after) == 0, after.st_size == Int64(bodySize) else { throw FileOperationFailure.destinationChanged }
        try check()
        progress(0, 1)
        return .init(relative: treeMember ?? "", device: after.st_dev, inode: after.st_ino, kind: after.st_mode & S_IFMT,
            birthSeconds: after.st_birthtimespec.tv_sec, birthNanoseconds: after.st_birthtimespec.tv_nsec,
            changedSeconds: after.st_ctimespec.tv_sec, changedNanoseconds: after.st_ctimespec.tv_nsec,
            size: after.st_size, contentSHA256: digest, publicQuarantineV1: treeMember == nil ? true : nil)
    }

    private func copyBody(to descriptor: Int32, check: () throws -> Void, progress: (UInt64, Int) -> Void) throws -> Data {
        switch body {
        case .memory(let data):
            try ProviderTransferSpool.write(data, to: descriptor, offset: 0, check: check) { progress(UInt64($0), 0) }
            return Data(SHA256.hash(data: data))
        case .staged(let staged):
            var hash = SHA256()
            try staged.readChunks(check: check) { data, offset in
                try ProviderTransferSpool.write(data, to: descriptor, offset: offset, check: check) { progress(UInt64($0), 0) }
                hash.update(data: data)
            }
            let digest = Data(hash.finalize())
            guard digest == staged.digest else { throw FileOperationFailure.copyContentMismatch }
            return digest
        }
    }
}
